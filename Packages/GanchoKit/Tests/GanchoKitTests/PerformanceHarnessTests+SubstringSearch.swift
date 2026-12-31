import Foundation
import GRDB
import Testing

@_spi(GanchoInternal) @testable import GanchoKit

extension PerformanceHarnessTests {
    @Test("Sparse fuzzy fallback over 100k rows stays within the warm search budget")
    func sparseFuzzyFallbackInMemoryBudget() async throws {
        let store = try await makeSeededStore()
        let queries = (0..<20).map { "zznomatch\($0)" }
        _ = try await store.search(ClipSearchQuery(text: queries[0]), limit: 50)

        var latencies: [Duration] = []
        for _ in 0..<Self.searchRounds {
            for query in queries {
                let start = ContinuousClock.now
                let hits = try await store.search(ClipSearchQuery(text: query), limit: 50)
                latencies.append(ContinuousClock.now - start)
                #expect(hits.isEmpty)
            }
        }
        let warm = LatencySummary(latencies)
        print(
            "perf: sparse fuzzy fallback (100k in-memory) median=\(warm.median) "
                + "p95=\(warm.p95) max=\(warm.maximum) "
                + "budget=\(Self.effectiveWarmSearchP95Budget)")
        #expect(
            warm.p95 < Self.effectiveWarmSearchP95Budget,
            "sparse fuzzy fallback p95 \(warm.p95) blew \(Self.effectiveWarmSearchP95Budget)")
    }

    @Test("Counting five fuzzy text saved filters stays within twice the warm search budget")
    func savedFilterCountBudget() async throws {
        let store = try await makeSeededStore()
        let rules = (0..<5).map { idx in
            SmartCollectionRule(name: "Filter \(idx)", textContains: "zznomatch\(idx)")
        }
        for rule in rules { _ = try await store.count(matching: rule) }

        let budget = Self.effectiveWarmSearchP95Budget * 2
        var samples: [Duration] = []
        for _ in 0..<Self.searchRounds {
            let start = ContinuousClock.now
            for rule in rules {
                #expect(try await store.count(matching: rule) == 0)
            }
            samples.append(ContinuousClock.now - start)
        }
        let warm = LatencySummary(samples)
        print(
            "perf: 5 fuzzy saved-filter counts (100k in-memory) median=\(warm.median) "
                + "p95=\(warm.p95) max=\(warm.maximum) budget=\(budget)")
        #expect(
            warm.p95 < budget,
            "5 saved-filter counts p95 \(warm.p95) blew \(budget)")

        let commonTerms = ["deploy", "meeting", "invoice", "review", "release"]
        let commonRules = commonTerms.map {
            SmartCollectionRule(name: "Common \($0)", textContains: $0)
        }
        for rule in commonRules { _ = try await store.count(matching: rule) }
        var ftsOnlySamples: [Duration] = []
        var totalSamples: [Duration] = []
        for _ in 0..<Self.searchRounds {
            let ftsStart = ContinuousClock.now
            for term in commonTerms {
                _ = try await store.writer.read { db in
                    var sql =
                        "SELECT COUNT(*) FROM clip JOIN clip_fts ON clip_fts.rowid = clip.rowid "
                        + "WHERE clip_fts MATCH ? AND clip.isArchived = 0"
                    var args: [any DatabaseValueConvertible] = ["\"\(term)\"*"]
                    GRDBClipboardStore.appendFilters(
                        for: ClipSearchQuery(text: term), to: &sql, arguments: &args)
                    return try Int.fetchOne(db, sql: sql, arguments: StatementArguments(args)) ?? 0
                }
            }
            ftsOnlySamples.append(ContinuousClock.now - ftsStart)

            let totalStart = ContinuousClock.now
            for rule in commonRules {
                #expect(try await store.count(matching: rule) > 0)
            }
            totalSamples.append(ContinuousClock.now - totalStart)
        }
        let ftsSummary = LatencySummary(ftsOnlySamples)
        let totalSummary = LatencySummary(totalSamples)
        let overhead = totalSummary.median - ftsSummary.median
        print(
            "perf: 5 common-prefix fuzzy counts (100k in-memory) fts-median=\(ftsSummary.median) "
                + "total-median=\(totalSummary.median) overhead=\(overhead) budget=\(budget)")
        #expect(overhead < budget, "5 common-prefix fallback overhead \(overhead) blew \(budget)")
    }

    @Test("Non-ASCII 500 x 4KB fallback benchmark (Foundation folding)")
    func nonASCIIFallbackBenchmark() async throws {
        let store = GRDBClipboardStore(
            writer: try DatabaseQueue(),
            blobs: BlobStore(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("perf-nonascii-\(UUID().uuidString)")))
        try store.migrate()
        let body = String(repeating: "café résumé naïve 日本語テキスト ", count: 100)
        let fixtures = (0..<GRDBClipboardStore.substringScanCeiling).map { index in
            (
                item: ClipItem(
                    kind: .text, title: "t\(index)", preview: "p\(index)",
                    contentHash: "na-\(index)"),
                content: ClipContent?.some(.text(body))
            )
        }
        try await store.importBatch(fixtures)
        _ = try await store.search(ClipSearchQuery(text: "zznomatch"), limit: 50)
        var samples: [Duration] = []
        for _ in 0..<3 {
            let start = ContinuousClock.now
            #expect(try await store.search(ClipSearchQuery(text: "zznomatch"), limit: 50).isEmpty)
            samples.append(ContinuousClock.now - start)
        }
        let summary = LatencySummary(samples)
        print(
            "perf: non-ASCII fallback (500 x 4KB, Foundation) median=\(summary.median) "
                + "p95=\(summary.p95) max=\(summary.maximum)")
    }
}

extension EncryptedStorePerformanceTests {
    #if SQLITE_HAS_CODEC
        @Test("Sparse fuzzy fallback over 20k encrypted 4KB rows stays within budget")
        func sparseFuzzyFallbackBudget() async throws {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("perf-fallback-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = try GRDBClipboardStore(
                directory: directory, passphrase: try KeychainPassphraseStore.generateKey())

            let body = String(repeating: "lorem ipsum dolor sit amet ", count: 150)
            let fixtures = (0..<Self.pagingScale).map { index in
                (
                    item: ClipItem(
                        kind: .text, title: "t\(index)", preview: "p\(index)",
                        contentHash: "h\(index)"),
                    content: ClipContent.text(body)
                )
            }
            try await store.importBatch(fixtures)

            let queries = (0..<10).map { "zznomatch\($0)" }
            _ = try await store.search(ClipSearchQuery(text: queries[0]), limit: 50)

            var samples: [Duration] = []
            for _ in 0..<3 {
                for query in queries {
                    let start = ContinuousClock.now
                    let hits = try await store.search(ClipSearchQuery(text: query), limit: 50)
                    samples.append(ContinuousClock.now - start)
                    #expect(hits.isEmpty)
                }
            }
            let summary = LatencySummary(samples)
            let budget = PerformanceHarnessTests.effectiveWarmSearchP95Budget
            print(
                "perf: sparse fuzzy fallback (20k x 4KB encrypted) median=\(summary.median) "
                    + "p95=\(summary.p95) max=\(summary.maximum) budget=\(budget)")
            #expect(
                summary.p95 < budget,
                "encrypted sparse fuzzy fallback p95 \(summary.p95) blew \(budget)")
        }
    #endif
}
