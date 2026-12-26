import Foundation
import GanchoKit
import Testing

@testable import GanchoAI

/// `ClipboardQA.answer` needs the on-device model (device-gated, non-deterministic),
/// but `retrieve` — the privacy-critical grounding step — is pure FTS and unit-
/// testable. This pins the contract the Shortcuts intent and the app both rely on.
@Suite("Ask your clipboard — retrieval is secret-safe")
struct ClipboardQATests {
    private func makeStore() throws -> (GRDBClipboardStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (try GRDBClipboardStore(directory: dir), dir)
    }

    @Test("retrieve() surfaces matching clips but never a sensitive one")
    func retrieveFiltersSensitive() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        try await store.insert(
            ClipItem(preview: "apollo mission notes", contentHash: "a1"),
            content: .text("apollo mission notes"))
        try await store.insert(
            ClipItem(preview: "apollo launch checklist", contentHash: "a2"),
            content: .text("apollo launch checklist"))
        try await store.insert(
            ClipItem(preview: "apollo root password", contentHash: "a3", isSensitive: true),
            content: .text("apollo root password hunter2"))

        let hits = await ClipboardQA.retrieve(question: "apollo", store: store, useSemantic: false)

        #expect(!hits.isEmpty, "FTS should surface the matching non-sensitive clips")
        #expect(
            hits.allSatisfy { !$0.isSensitive },
            "a sensitive clip must never reach the grounding set, even when it matches")
        #expect(hits.contains { $0.preview == "apollo mission notes" })
    }

    @Test("retrieve() is empty for a blank question")
    func retrieveEmptyForBlank() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.insert(ClipItem(preview: "x", contentHash: "x"), content: .text("x"))

        let hits = await ClipboardQA.retrieve(question: "   ", store: store, useSemantic: false)
        #expect(hits.isEmpty)
    }

    @Test("retrieve() excludes intrinsically masked kinds even when isSensitive is false")
    func retrieveExcludesIntrinsicallyMaskedKinds() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        try await store.insert(
            ClipItem(
                kind: .jwt, preview: "apollo jwt token", contentHash: "j1", isSensitive: false),
            content: .text("apollo jwt token"))
        try await store.insert(
            ClipItem(
                kind: .creditCard, preview: "apollo card", contentHash: "c1", isSensitive: false),
            content: .text("apollo card"))
        try await store.insert(
            ClipItem(kind: .text, preview: "apollo doc", contentHash: "t1", isSensitive: false),
            content: .text("apollo doc"))

        let hits = await ClipboardQA.retrieve(question: "apollo", store: store, useSemantic: false)
        #expect(hits.map(\.preview) == ["apollo doc"])
    }

    @Test(
        "retrieve() filters sensitive rows in FTS so non-sensitive hits beyond top 6 still surface")
    func retrieveFiltersSensitiveBeforeLimit() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        // Oldest clip is safe; 7 newer matching clips are sensitive.
        try await store.insert(
            ClipItem(
                createdAt: base, preview: "nebula safe checklist", contentHash: "safe1",
                isSensitive: false),
            content: .text("nebula safe checklist"))
        for idx in 1...7 {
            try await store.insert(
                ClipItem(
                    createdAt: base.addingTimeInterval(TimeInterval(idx * 10)),
                    preview: "nebula secret \(idx)", contentHash: "sec\(idx)", isSensitive: true),
                content: .text("nebula secret \(idx)"))
        }

        let hits = await ClipboardQA.retrieve(question: "nebula", store: store, useSemantic: false)
        #expect(hits.map(\.preview) == ["nebula safe checklist"])
    }
}
