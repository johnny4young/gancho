import CryptoKit
import Foundation
import GRDB
import Testing

@_spi(GanchoInternal) @testable import GanchoKit

@Suite("Portable archive — restored ids are canonical")
struct GanchoArchiveIDTests {
    private func makeStore() throws -> GRDBClipboardStore {
        let store = GRDBClipboardStore(
            writer: try DatabaseQueue(),
            blobs: BlobStore(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("arch-id-\(UUID().uuidString)")))
        try store.migrate()
        return store
    }

    /// Rewrites clips.json through `transform` and refreshes its checksum.
    private func rewriteRows(in directory: URL, _ transform: ([ClipRow]) -> [ClipRow]) throws {
        let clips = directory.appendingPathComponent("clips.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(
            transform(try decoder.decode([ClipRow].self, from: Data(contentsOf: clips))))
        try replaceClips(in: directory, with: data)
    }

    private func replaceClips(in directory: URL, with data: Data) throws {
        try data.write(
            to: directory.appendingPathComponent("clips.json"), options: .atomic)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let manifestURL = directory.appendingPathComponent("manifest.json")
        var manifest = try decoder.decode(
            GanchoArchive.Manifest.self, from: Data(contentsOf: manifestURL))
        manifest.checksums["clips.json"] = SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }.joined()
        try encoder.encode(manifest).write(to: manifestURL, options: .atomic)
    }

    @Test("Malformed ids get a fresh UUID and lowercase ids are canonicalized")
    func idsAreValidated() async throws {
        let source = try makeStore()
        let lower = UUID()
        try await source.insert(ClipItem(preview: "a", contentHash: "a"), content: .text("a"))
        try await source.insert(ClipItem(preview: "b", contentHash: "b"), content: .text("b"))
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-id-\(UUID().uuidString).ganchoarchive")
        defer { try? FileManager.default.removeItem(at: dir) }
        try await GanchoArchive.export(from: source, to: dir)
        try rewriteRows(in: dir) { rows in
            var rows = rows
            rows[0].id = "not-a-uuid"
            rows[1].id = lower.uuidString.lowercased()
            return rows
        }

        let target = try makeStore()
        _ = try await GanchoArchive.restore(from: dir, into: target)

        let ids = try await target.writer.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM clip")
        }
        #expect(ids.count == 2)
        #expect(ids.allSatisfy { UUID(uuidString: $0)?.uuidString == $0 })
        #expect(ids.contains(lower.uuidString))
        #expect(try await target.content(for: lower) != nil)
    }

    @Test("An archive from before Literal text restores, and escape-only snippets turn literal")
    func archiveWithoutLiteralColumnRestores() async throws {
        let source = try makeStore()
        let bodies = [#"a\{2,3\}"#, "Hi {name}"]
        for body in bodies {
            let saved = try await source.saveSnippet(title: body, text: body)
            _ = try await source.updateSnippetDraft(
                id: saved.id, title: body, text: body, keyword: nil, isLiteralText: false)
        }
        try await source.insert(
            ClipItem(title: "clip", preview: "c", contentHash: "c"), content: .text(bodies[0]))
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-old-\(UUID().uuidString).ganchoarchive")
        defer { try? FileManager.default.removeItem(at: dir) }
        try await GanchoArchive.export(from: source, to: dir)

        let current = try makeStore()
        _ = try await GanchoArchive.restore(from: dir, into: current)
        #expect(try await current.items().allSatisfy { !$0.isLiteralText }, "an explicit off stays")

        let clips = dir.appendingPathComponent("clips.json")
        var rows = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: clips)) as? [[String: Any]])
        for index in rows.indices {
            #expect(rows[index].removeValue(forKey: "isLiteralText") != nil)
        }
        try replaceClips(in: dir, with: JSONSerialization.data(withJSONObject: rows))

        let target = try makeStore()
        #expect(try await GanchoArchive.restore(from: dir, into: target).inserted == 3)
        let literal = try await target.writer.read { db in
            try String.fetchAll(db, sql: "SELECT title FROM clip WHERE isLiteralText = 1")
        }
        #expect(literal == [bodies[0]])
    }
}
