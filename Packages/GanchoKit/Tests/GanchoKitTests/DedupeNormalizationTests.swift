import Foundation
import GRDB
import Testing

@_spi(GanchoInternal) @testable import GanchoKit

@Suite("ContentNormalizer — canonical text")
struct ContentNormalizerTests {
    @Test(
        "Tracking parameters are stripped, functional ones survive",
        arguments: [
            (
                "https://example.com/article?utm_source=x&utm_campaign=y&id=42",
                "https://example.com/article?id=42"
            ),
            (
                "https://shop.example.com/item?fbclid=abc123",
                "https://shop.example.com/item"
            ),
            (
                "https://example.com/path?gclid=1&page=2&msclkid=9",
                "https://example.com/path?page=2"
            ),
            // No query → untouched.
            ("https://example.com/plain", "https://example.com/plain"),
            // Non-URL text → untouched, even if it smells like one.
            ("not a url utm_source=x", "not a url utm_source=x")
        ])
    func stripsTracking(input: String, expected: String) {
        #expect(ContentNormalizer.normalizeURL(input) == expected)
    }

    @Test("Canonical text only rewrites URLs")
    func canonicalOnlyTouchesURLs() {
        let prose = "read https://example.com?utm_source=x later"
        #expect(ContentNormalizer.canonicalText(prose, kind: .text) == prose)
        #expect(
            ContentNormalizer.canonicalText(
                " https://example.com/a?utm_source=n ", kind: .url)
                == "https://example.com/a")
    }
}

@Suite("Store dedupe — move to top, device-aware")
struct StoreDedupeTests {
    private func makeStore() throws -> GRDBClipboardStore {
        let store = GRDBClipboardStore(
            writer: try DatabaseQueue(),
            blobs: BlobStore(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("dedupe-\(UUID().uuidString)")))
        try store.migrate()
        return store
    }

    @Test("Copying the same text 5 times yields 1 item with fresh lastUsedAt")
    func fiveCopiesOneItem() async throws {
        let store = try makeStore()
        let hash = ClipItem.hash(of: "same text", kind: .text)

        var lastReturned: ClipItem?
        for _ in 0..<5 {
            lastReturned = try await store.insert(
                ClipItem(preview: "same text", contentHash: hash),
                content: .text("same text"))
        }

        #expect(try await store.count() == 1)
        #expect(lastReturned?.lastUsedAt != nil, "re-copy must refresh lastUsedAt")
    }

    @Test("Re-copy floats the item back to the top of browse order and Today bucket")
    func recopyMovesToTopOfBrowseAndTodayBucket() async throws {
        let store = try makeStore()
        // Real clock, because the store stamps the re-copy with it; `recent` stays within today.
        let now = Date()
        let pinned = ClipItem(
            createdAt: now.addingTimeInterval(-5 * 86_400), preview: "pinned",
            contentHash: "h-pinned", isPinned: true)
        let old = ClipItem(
            createdAt: now.addingTimeInterval(-3 * 86_400), preview: "older", contentHash: "h-old")
        let recent = ClipItem(
            createdAt: max(Calendar.current.startOfDay(for: now), now.addingTimeInterval(-60)),
            preview: "newer", contentHash: "h-new")
        for clip in [pinned, old, recent] {
            try await store.insert(clip, content: .text(clip.preview))
        }

        let stored = try await store.insert(
            ClipItem(createdAt: now, preview: "older", contentHash: "h-old"),
            content: .text("older"))

        let browse = try await store.recentForBrowse(offset: 0, limit: 10)
        #expect(stored.id == old.id)
        #expect(browse.map(\.id) == [pinned.id, old.id, recent.id])
        let groups = ClipSections.grouped(browse, now: now)
        #expect(groups.map(\.section) == [.pinned, .date(.today)])
        #expect(groups.last?.clips.first?.id == old.id)
    }

    @Test("A future-dated duplicate cannot pin itself above the present")
    func futureDatedRecopyIsClamped() async throws {
        let store = try makeStore()
        let original = ClipItem(
            createdAt: Date.now.addingTimeInterval(-3 * 86_400), preview: "skew",
            contentHash: "h-skew")
        try await store.insert(original, content: .text("skew"))

        let stored = try await store.insert(
            ClipItem(
                createdAt: Date.now.addingTimeInterval(3_600), preview: "skew",
                contentHash: "h-skew"),
            content: .text("skew"))

        #expect(stored.createdAt <= Date.now)
        #expect(stored.createdAt > original.createdAt)

        let memory = InMemoryClipboardStore()
        try await memory.insert(original, content: .text("skew"))
        let memoryStored = try await memory.insert(
            ClipItem(
                createdAt: Date.now.addingTimeInterval(3_600), preview: "skew",
                contentHash: "h-skew"),
            content: .text("skew"))
        #expect(memoryStored.createdAt <= Date.now)
    }

    @Test("InMemoryClipboardStore advances createdAt on recopy")
    func inMemoryRecopyAdvancesCreatedAt() async throws {
        let store = InMemoryClipboardStore()
        let oldDate = Date.now.addingTimeInterval(-3 * 86_400)
        let original = ClipItem(createdAt: oldDate, preview: "memo", contentHash: "h-memo")
        try await store.insert(original, content: .text("memo"))

        let recopyDate = Date.now
        let stored = try await store.insert(
            ClipItem(createdAt: recopyDate, preview: "memo", contentHash: "h-memo"),
            content: .text("memo"))

        #expect(stored.id == original.id)
        #expect(abs(stored.createdAt.timeIntervalSince(recopyDate)) < 1)
    }

    @Test("InMemoryClipboardStore adopts incoming expiry when recopying an un-expiring bare JWT")
    func inMemoryRecopyAdoptsExpiryForProtectedRow() async throws {
        let store = InMemoryClipboardStore()
        let oldDate = Date.now.addingTimeInterval(-3_600)
        let original = ClipItem(
            createdAt: oldDate, kind: .jwt, preview: "●●●● w5c", contentHash: "h-jwt",
            isSensitive: false, expiresAt: nil)
        try await store.insert(original, content: .text("synthetic-jwt"))

        let incomingExpiry = Date.now.addingTimeInterval(1_800)
        let stored = try await store.insert(
            ClipItem(
                createdAt: Date.now, kind: .jwt, preview: "●●●● w5c", contentHash: "h-jwt",
                isSensitive: false, expiresAt: incomingExpiry),
            content: .text("synthetic-jwt"))

        #expect(stored.id == original.id)
        #expect(stored.expiresAt == incomingExpiry)
    }

    @Test("Re-copy floats the item back to the top of the list")
    func recopyMovesToTop() async throws {
        let store = try makeStore()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let first = ClipItem(
            createdAt: base, lastUsedAt: base, preview: "older", contentHash: "h-old")
        let second = ClipItem(
            createdAt: base.addingTimeInterval(60), lastUsedAt: base.addingTimeInterval(60),
            preview: "newer", contentHash: "h-new")
        try await store.insert(first, content: .text("older"))
        try await store.insert(second, content: .text("newer"))

        // Re-copy the OLDER content.
        try await store.insert(
            ClipItem(preview: "older", contentHash: "h-old"), content: .text("older"))

        let items = try await store.items()
        #expect(items.map(\.preview) == ["older", "newer"])
        #expect(try await store.count() == 2)
    }

    @Test("A freshly captured clip sorts above an older, previously-used clip")
    func freshClipBeatsUsedClip() async throws {
        let store = try makeStore()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        // An older clip that was used once (non-nil lastUsedAt, in the past).
        let used = ClipItem(
            createdAt: base, lastUsedAt: base.addingTimeInterval(60),
            preview: "used", contentHash: "h-used")
        // A brand-new clip captured later, never re-used (lastUsedAt nil).
        let fresh = ClipItem(
            createdAt: base.addingTimeInterval(120), lastUsedAt: nil,
            preview: "fresh", contentHash: "h-fresh")
        try await store.insert(used, content: .text("used"))
        try await store.insert(fresh, content: .text("fresh"))

        // Recency coalesces lastUsedAt with createdAt: the fresh clip's createdAt
        // beats the used clip's older lastUsedAt, so it sorts first. Ordering by
        // lastUsedAt alone (NULLs last) would wrongly sink the new clip below it.
        #expect(try await store.items().map(\.preview) == ["fresh", "used"])
    }

    @Test("Same content from another device stays a separate row (no sync loops)")
    func deviceScopedDedupe() async throws {
        let store = try makeStore()
        let hash = ClipItem.hash(of: "shared", kind: .text)

        try await store.insert(
            ClipItem(preview: "shared", contentHash: hash, sourceDeviceName: "Mac"),
            content: .text("shared"))
        try await store.insert(
            ClipItem(preview: "shared", contentHash: hash, sourceDeviceName: "iPhone"),
            content: .text("shared"))

        #expect(try await store.count() == 2, "cross-device rows must not merge")
    }

    @Test("A stamped capture never adopts a legacy NULL-provenance row")
    func stampedCaptureKeepsLegacyRowSeparate() async throws {
        let store = try makeStore()
        let hash = ClipItem.hash(of: "legacy", kind: .text)
        // A row captured before provenance stamping shipped: NULL device name.
        try await store.insert(
            ClipItem(preview: "legacy", contentHash: hash), content: .text("legacy"))

        // Re-copying the same content on a device that now stamps its name
        // must insert a fresh row — the NULL row's origin is unknowable (it
        // may have synced from another device), so adopting it could claim
        // false provenance. One-time duplicate, accepted by design.
        try await store.insert(
            ClipItem(preview: "legacy", contentHash: hash, sourceDeviceName: "Mac"),
            content: .text("legacy"))
        #expect(try await store.count() == 2, "NULL and stamped rows stay distinct")

        // Same device re-copying again refreshes the stamped row: still 2.
        try await store.insert(
            ClipItem(preview: "legacy", contentHash: hash, sourceDeviceName: "Mac"),
            content: .text("legacy"))
        #expect(try await store.count() == 2, "same (hash, device) dedupes")
    }

    @Test("Sheets-style rich noise dedupes via the plain-text hash")
    func richNoiseDedupes() async throws {
        let store = try makeStore()
        // Two copies of the same cell: the rich payload differs (fresh UUID
        // each time, as Google Sheets does) but the plain text is identical —
        // the pipeline hashes plain text, so they collapse.
        let plain = "Q3 revenue 1,284"
        let hash = ClipItem.hash(of: plain, kind: .text)
        try await store.insert(
            ClipItem(preview: plain, contentHash: hash), content: .text(plain))
        try await store.insert(
            ClipItem(preview: plain, contentHash: hash), content: .text(plain))

        #expect(try await store.count() == 1)
    }
}
