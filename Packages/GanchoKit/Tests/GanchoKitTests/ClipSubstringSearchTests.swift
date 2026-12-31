import Foundation
import GRDB
import Testing

@_spi(GanchoInternal) @testable import GanchoKit

@Suite("Clip substring search fallback")
struct ClipSubstringSearchTests {
    private func makeStore() throws -> GRDBClipboardStore {
        let store = GRDBClipboardStore(
            writer: try DatabaseQueue(),
            blobs: BlobStore(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("substring-search-\(UUID().uuidString)")))
        try store.migrate()
        return store
    }

    private func insertText(
        _ text: String,
        into store: GRDBClipboardStore,
        title: String = "",
        preview: String? = nil,
        createdAt: Date = .now,
        id: UUID = UUID(),
        kind: ClipContentKind = .text,
        sourceAppBundleID: String? = nil,
        sourceDeviceName: String? = nil,
        isPinned: Bool = false,
        isSensitive: Bool = false,
        expiresAt: Date? = nil
    ) async throws -> ClipItem {
        let item = ClipItem(
            id: id, createdAt: createdAt, kind: kind, title: title,
            preview: preview ?? text, contentHash: "h-\(id.uuidString)",
            sourceAppBundleID: sourceAppBundleID, sourceDeviceName: sourceDeviceName,
            isPinned: isPinned, isSensitive: isSensitive, expiresAt: expiresAt)
        return try await store.insert(item, content: .text(text))
    }

    @Test(
        "Fuzzy mode finds mid-word, domain, numeric, and CJK substrings",
        arguments: [
            ("state", "useState(false)"),
            ("token", "userAccessToken"),
            ("empresa", "api.miempresa.com"),
            ("900123456", "NIT900123456"),
            ("渋谷", "東京都渋谷区道玄坂")
        ])
    func findsReportedSubstrings(query: String, body: String) async throws {
        let store = try makeStore()
        let clip = try await insertText(body, into: store)

        let hits = try await store.search(ClipSearchQuery(text: query), limit: 10)
        #expect(hits.map(\.id) == [clip.id])
    }

    @Test("FTS hits stay ahead of fallback hits with deterministic tie-breaking and no duplicates")
    func orderingDedupeAndFullPages() async throws {
        let store = try makeStore()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let ftsPrimary = try await insertText(
            "state machine", into: store, createdAt: base.addingTimeInterval(10))
        let ftsAlsoMid = try await insertText(
            "state useState", into: store, createdAt: base.addingTimeInterval(20))
        let lowID = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let highID = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        let fallbackTieLow = try await insertText(
            "useState(1)", into: store, createdAt: base.addingTimeInterval(5), id: lowID)
        let fallbackTieHigh = try await insertText(
            "useState(2)", into: store, createdAt: base.addingTimeInterval(5), id: highID)
        let fallbackOldest = try await insertText(
            "getState()", into: store, createdAt: base.addingTimeInterval(1))

        let allHits = try await store.search(ClipSearchQuery(text: "state"), limit: 10)
        let ftsSet: Set<UUID> = [ftsPrimary.id, ftsAlsoMid.id]
        #expect(allHits.count == 5)
        #expect(Set(allHits.prefix(2).map(\.id)) == ftsSet)
        #expect(
            Array(allHits.suffix(3).map(\.id)) == [
                fallbackTieHigh.id, fallbackTieLow.id, fallbackOldest.id
            ])

        let paged = try await store.search(ClipSearchQuery(text: "state"), limit: 4)
        #expect(paged.count == 4)
        #expect(Set(paged.prefix(2).map(\.id)) == ftsSet)
        #expect(Array(paged.suffix(2).map(\.id)) == [fallbackTieHigh.id, fallbackTieLow.id])
    }

    @Test("Multi-token fallback requires all tokens across allowed fields")
    func multiTokenMatching() async throws {
        let store = try makeStore()
        let split = try await insertText(
            "userAccessToken", into: store, title: "miCafe notes", preview: "summary")
        _ = try await insertText("userAccessToken only", into: store, title: "unrelated")

        let hits = try await store.search(ClipSearchQuery(text: "cafe token"), limit: 10)
        #expect(hits.map(\.id) == [split.id])
    }

    @Test(
        "Fallback matches case- and diacritic-insensitively",
        arguments: [
            ("CAFÉ", "café"),
            ("funcion", "miFunción"),
            ("cafe", "miCafé"),
            ("cafe token", "café userAccessToken")
        ])
    func unicodeFolding(query: String, body: String) async throws {
        let store = try makeStore()
        let clip = try await insertText(body, into: store)

        let hits = try await store.search(ClipSearchQuery(text: query), limit: 10)
        #expect(hits.map(\.id) == [clip.id])
    }

    @Test("SQL wildcards and FTS operators match literally without throwing")
    func literalMetacharacters() async throws {
        let store = try makeStore()
        let percent = try await insertText("discount is 100% today", into: store)
        let underscore = try await insertText("name is foo_bar_baz", into: store)
        let backslash = try await insertText(#"path is a\b\c"#, into: store)
        _ = try await insertText("name is fooxbar", into: store)

        #expect(
            try await store.search(ClipSearchQuery(text: "100%"), limit: 10).map(\.id)
                == [percent.id])
        #expect(
            try await store.search(ClipSearchQuery(text: "foo_bar"), limit: 10).map(\.id)
                == [underscore.id])
        #expect(
            try await store.search(ClipSearchQuery(text: #"a\b"#), limit: 10).map(\.id)
                == [backslash.id])
        for op in ["\"state\"", "st*", "foo AND (bar", "^:state"] {
            _ = try await store.search(ClipSearchQuery(text: op), limit: 10)
        }
    }

    @Test("Short Latin and punctuation-only queries skip fallback, single CJK runs it")
    func shortTokenAndPunctuationGuard() async throws {
        let store = try makeStore()
        _ = try await insertText("useState(false)", into: store)
        _ = try await insertText("xa---yb", into: store)
        let cjk = try await insertText("東京都渋谷区道玄坂", into: store)

        for skipped in ["s", "-", "---", "a b"] {
            #expect(
                try await store.search(ClipSearchQuery(text: skipped), limit: 10).isEmpty,
                "\(skipped) must skip substring fallback")
        }
        #expect(
            try await store.search(ClipSearchQuery(text: "渋"), limit: 10).map(\.id) == [cjk.id])
    }

    @Test("Fallback respects SQL filters, field scopes, limits, and caller opt-outs")
    func filtersAndOptOuts() async throws {
        let store = try makeStore()
        let board = try await store.createPinboard(name: "Engineering")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let keep = try await insertText(
            "useState(true)", into: store, createdAt: t0, kind: .code,
            sourceAppBundleID: "com.example.editor", sourceDeviceName: "Mac", isPinned: true)
        try await store.assign(clipID: keep.id, toBoard: board.id)
        _ = try await insertText(
            "useState(secret)", into: store, createdAt: t0, isSensitive: true)
        _ = try await insertText(
            "useState(expired)", into: store, createdAt: t0,
            expiresAt: .now.addingTimeInterval(-60))
        _ = try await insertText(
            "useState(other)", into: store, createdAt: t0.addingTimeInterval(100), kind: .text,
            sourceAppBundleID: "com.example.other", sourceDeviceName: "iPhone")

        let filtered = ClipSearchQuery(
            text: "state", kinds: [.code], sourceAppBundleID: "com.example.editor",
            dateRange: t0...t0.addingTimeInterval(10),
            createdBefore: t0.addingTimeInterval(10), deviceName: "Mac", boardID: board.id,
            markedOnly: true, pinnedOnly: true, includedIDs: [keep.id], excludesSensitive: true)
        #expect(try await store.search(filtered, limit: 10).map(\.id) == [keep.id])

        let noSensitive = try await store.search(
            ClipSearchQuery(text: "state", excludesSensitive: true), limit: 10)
        #expect(noSensitive.allSatisfy { !$0.isSensitive })
        #expect(!noSensitive.contains { $0.preview.contains("expired") })

        #expect(
            try await store.search(
                ClipSearchQuery(text: "state", mode: .exact), limit: 10
            ).isEmpty)
        #expect(try await store.search(ClipSearchQuery(text: "state"), limit: 0).isEmpty)
        #expect(
            try await store.search(
                ClipSearchQuery(text: "state", metadataOnly: true, bodyOnly: true), limit: 10
            ).isEmpty)
        #expect(
            try await store.search(
                ClipSearchQuery(text: "state", allowsSubstringFallback: false), limit: 10
            ).isEmpty)
        let keyboardQuery = KeyboardClips.query(text: "state")
        #expect(!keyboardQuery.allowsSubstringFallback)
        #expect(try await store.search(keyboardQuery, limit: 10).isEmpty)
    }

    @Test("metadataOnly and bodyOnly isolate fallback fields strictly")
    func fieldScopeIsolation() async throws {
        let store = try makeStore()
        let titleOnly = try await insertText(
            "plain body", into: store, title: "prefixTitleToken", preview: "summary")
        let bodyOnly = try await insertText(
            "contains midBodyNeedle", into: store, title: "plain title", preview: "summary")

        #expect(
            try await store.search(
                ClipSearchQuery(text: "TitleToken", metadataOnly: true), limit: 10
            ).map(\.id) == [titleOnly.id])
        #expect(
            try await store.search(
                ClipSearchQuery(text: "BodyNeedle", metadataOnly: true), limit: 10
            ).isEmpty)
        #expect(
            try await store.search(
                ClipSearchQuery(text: "BodyNeedle", bodyOnly: true), limit: 10
            ).map(\.id) == [bodyOnly.id])
        #expect(
            try await store.search(
                ClipSearchQuery(text: "TitleToken", bodyOnly: true), limit: 10
            ).isEmpty)
    }

    @Test("Fallback bounds scan ceiling and SQL haystack length, and filters extend reach")
    func boundsAndNarrowing() async throws {
        let store = try makeStore()
        let ceiling = GRDBClipboardStore.substringScanCeiling
        let old = try await insertText(
            "legacyUseState()", into: store, createdAt: Date(timeIntervalSince1970: 1_600_000_000),
            kind: .code)
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let fillers = (0..<ceiling).map { idx in
            (
                item: ClipItem(
                    createdAt: base.addingTimeInterval(Double(idx)),
                    kind: .text, preview: "filler \(idx)", contentHash: "fill-\(idx)"),
                content: ClipContent?.some(.text("filler text \(idx)"))
            )
        }
        try await store.importBatch(fillers)

        #expect(try await store.search(ClipSearchQuery(text: "state"), limit: 10).isEmpty)
        #expect(
            try await store.search(
                ClipSearchQuery(text: "state", kinds: [.code]), limit: 10
            ).map(\.id) == [old.id])

        let beyond = String(repeating: "x", count: GRDBClipboardStore.substringHaystackLimit)
        _ = try await insertText(
            beyond + "deepNeedle", into: store, preview: "short",
            createdAt: base.addingTimeInterval(100_000))
        #expect(try await store.search(ClipSearchQuery(text: "deepNeedle"), limit: 10).isEmpty)
    }

    @Test("Oversized token counts and lengths skip fallback without blocking FTS hits")
    func oversizedTokenLimits() async throws {
        let store = try makeStore()
        _ = try await insertText("useState(false)", into: store)
        let ftsHit = try await insertText(
            "alpha beta gamma delta epsilon zeta eta theta state", into: store)

        let nineTokens = "alpha beta gamma delta epsilon zeta eta theta state"
        let nineHits = try await store.search(ClipSearchQuery(text: nineTokens), limit: 10)
        #expect(nineHits.map(\.id) == [ftsHit.id])

        let longASCII = String(repeating: "a", count: ClipSearchQuery.substringMaxTokenBytes + 1)
        _ = try await insertText("prefix\(longASCII)suffix", into: store, preview: "long-ascii")
        #expect(try await store.search(ClipSearchQuery(text: longASCII), limit: 10).isEmpty)

        // 43 CJK characters encode to 129 UTF-8 bytes, exceeding the 128-byte cap.
        let longCJK = String(repeating: "渋", count: 43)
        _ = try await insertText("前\(longCJK)後", into: store, preview: "long-cjk")
        #expect(try await store.search(ClipSearchQuery(text: longCJK), limit: 10).isEmpty)
    }

    @Test("KMP matcher stays linear on adversarial repeating inputs")
    func kmpMatcherLinearTime() async throws {
        let haystack = String(repeating: "a", count: 100_000)
        let needle50k = Array((String(repeating: "a", count: 50_000) + "b").utf8)
        let lps = GRDBClipboardStore.computeKMPPrefixTable(needle50k)
        let directStart = ContinuousClock.now
        let directFound = haystack.utf8.withContiguousStorageIfAvailable { buf in
            GRDBClipboardStore.containsLowerASCIINeedle(
                buf, count: buf.count, needle: needle50k, lps: lps)
        }
        let directElapsed = ContinuousClock.now - directStart
        #expect(directFound == false)
        #expect(directElapsed < .milliseconds(50), "KMP 50k took \(directElapsed)")

        let store = try makeStore()
        _ = try await insertText(haystack, into: store, preview: "repeating")
        let query128 = String(repeating: "a", count: 127) + "b"
        let searchStart = ContinuousClock.now
        let hits = try await store.search(ClipSearchQuery(text: query128), limit: 10)
        let searchElapsed = ContinuousClock.now - searchStart
        #expect(hits.isEmpty)
        #expect(searchElapsed < .milliseconds(50), "search 128B took \(searchElapsed)")
    }

    @Test("Substring scan SQL selects createdAt index or source-app index appropriately")
    func queryPlannerUsesExpectedIndexes() async throws {
        let store = try makeStore()
        try await store.writer.read { db in
            let (globalSQL, globalArgs) = GRDBClipboardStore.substringScanSQL(
                for: ClipSearchQuery(text: "state"), idColumn: "clip.id AS id")
            let globalPlan = try Row.fetchAll(
                db, sql: "EXPLAIN QUERY PLAN " + globalSQL, arguments: globalArgs
            ).map { String(describing: $0["detail"] as String? ?? "") }
            #expect(
                globalPlan.contains { $0.contains("clip_on_createdAt") },
                "expected clip_on_createdAt, got \(globalPlan)")

            let (appSQL, appArgs) = GRDBClipboardStore.substringScanSQL(
                for: ClipSearchQuery(text: "state", sourceAppBundleID: "com.example.editor"),
                idColumn: "clip.id AS id")
            let appPlan = try Row.fetchAll(
                db, sql: "EXPLAIN QUERY PLAN " + appSQL, arguments: appArgs
            ).map { String(describing: $0["detail"] as String? ?? "") }
            #expect(
                appPlan.contains { $0.contains("idx_clip_source_app") },
                "expected idx_clip_source_app, got \(appPlan)")
        }
    }
}
