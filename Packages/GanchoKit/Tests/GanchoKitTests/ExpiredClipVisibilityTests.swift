import Foundation
import GRDB
import Testing

@_spi(GanchoInternal) @testable import GanchoKit

@Suite("Expired clips stay hidden until retention purges them")
struct ExpiredClipVisibilityTests {
    private func makeStore() throws -> GRDBClipboardStore {
        let store = GRDBClipboardStore(
            writer: try DatabaseQueue(),
            blobs: BlobStore(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("expired-\(UUID().uuidString)")))
        try store.migrate()
        return store
    }

    @Test("Lists, search, count and content skip a row past its expiry")
    func expiredRowIsHidden() async throws {
        let store = try makeStore()
        let live = ClipItem(preview: "shared live", contentHash: "live")
        let expired = ClipItem(
            preview: "shared expired", contentHash: "expired",
            expiresAt: Date.now.addingTimeInterval(-1))
        try await store.insert(live, content: .text("shared live"))
        try await store.insert(expired, content: .text("shared expired"))

        #expect(try await store.items(offset: 0, limit: 10).map(\.id) == [live.id])
        #expect(try await store.recentForBrowse(offset: 0, limit: 10).map(\.id) == [live.id])
        #expect(try await store.items(ids: [live.id, expired.id]).map(\.id) == [live.id])
        #expect(try await store.count() == 1)
        #expect(try await store.search(ClipSearchQuery(text: "shared")).map(\.id) == [live.id])
        #expect(
            try await store.search(ClipSearchQuery(text: "shar.d", mode: .regex)).map(\.id)
                == [live.id])
        #expect(try await store.content(for: expired.id) == nil)
        #expect(try await store.content(for: live.id) == .text("shared live"))
    }

    @Test("Recopying content whose row already expired shows it again with a fresh window")
    func recopyAfterExpiryIsVisible() async throws {
        let store = try makeStore()
        let stale = ClipItem(
            createdAt: Date.now.addingTimeInterval(-3_600), kind: .secret, preview: "••••",
            contentHash: "same", isSensitive: true, expiresAt: Date.now.addingTimeInterval(-60))
        try await store.insert(stale, content: .text("s3cret"))
        #expect(try await store.items(offset: 0, limit: 10).isEmpty)

        let window = Date.now.addingTimeInterval(600)
        let recopy = ClipItem(
            kind: .secret, preview: "••••", contentHash: "same", isSensitive: true,
            expiresAt: window)
        let stored = try await store.insert(recopy, content: .text("s3cret"))

        #expect(stored.id == stale.id, "still one row: the recopy dedupes onto it")
        let visible = try await store.items(offset: 0, limit: 10)
        #expect(visible.map(\.id) == [stale.id])
        #expect(abs(try #require(visible.first?.expiresAt).timeIntervalSince(window)) < 1)
        #expect(try #require(visible.first).createdAt > stale.createdAt)
    }

    @Test("Recopying an expired secret without a new expiry keeps its expiry")
    func recopyExpiredSecretWithoutExpiryKeepsExpiry() async throws {
        let store = try makeStore()
        let stale = ClipItem(
            createdAt: Date.now.addingTimeInterval(-3_600), kind: .secret, preview: "••••",
            contentHash: "secret-no-expiry", isSensitive: true,
            expiresAt: Date.now.addingTimeInterval(-60))
        try await store.insert(stale, content: .text("s3cret"))

        let stored = try await store.insert(
            ClipItem(kind: .secret, preview: "••••", contentHash: "secret-no-expiry"),
            content: .text("s3cret"))

        #expect(stored.expiresAt != nil)
        #expect(try await store.items(offset: 0, limit: 10).isEmpty)
    }

    @Test("Recopying a live clip advances capture time while keeping its expiry")
    func recopyBeforeExpiryKeepsExpiryAndAdvancesCaptureTime() async throws {
        let store = try makeStore()
        let expiry = Date.now.addingTimeInterval(120)
        let original = ClipItem(
            createdAt: Date.now.addingTimeInterval(-3_600), preview: "note", contentHash: "live",
            expiresAt: expiry)
        try await store.insert(original, content: .text("note"))

        let recopyAt = Date.now
        let stored = try await store.insert(
            ClipItem(createdAt: recopyAt, preview: "note", contentHash: "live"),
            content: .text("note"))

        #expect(stored.createdAt > original.createdAt)
        #expect(abs(stored.createdAt.timeIntervalSince(recopyAt)) < 1)
        #expect(abs(try #require(stored.expiresAt).timeIntervalSince(expiry)) < 1)
    }

    @Test("A pinned non-sensitive row retention keeps stays visible past its date")
    func retainedRowStaysVisible() async throws {
        let store = try makeStore()
        let pinned = ClipItem(
            preview: "kept", contentHash: "kept", isPinned: true,
            expiresAt: Date.now.addingTimeInterval(-1))
        try await store.insert(pinned, content: .text("kept"))

        #expect(try await store.items(offset: 0, limit: 10).map(\.id) == [pinned.id])
        #expect(try await store.content(for: pinned.id) == .text("kept"))
    }

    @Test("Metadata-only search matches title and preview but not the body")
    func metadataOnlySearch() async throws {
        let store = try makeStore()
        let item = ClipItem(title: "Invoice", preview: "Invoice", contentHash: "m")
        try await store.insert(item, content: .text("Invoice body with hidden-term"))

        let body = ClipSearchQuery(text: "hidden", metadataOnly: true)
        let title = ClipSearchQuery(text: "invoice", metadataOnly: true)
        let exact = ClipSearchQuery(text: "hidden-term", mode: .exact, metadataOnly: true)

        #expect(try await store.search(body).isEmpty)
        #expect(try await store.search(exact).isEmpty)
        #expect(try await store.search(title).map(\.id) == [item.id])
        #expect(try await store.search(ClipSearchQuery(text: "hidden")).map(\.id) == [item.id])
    }
}
