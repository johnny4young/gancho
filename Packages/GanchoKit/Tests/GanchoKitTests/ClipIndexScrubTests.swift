import Foundation
import GRDB
import Testing

@_spi(GanchoInternal) @testable import GanchoKit

@Suite("Search index scrub — deleted text leaves the index after the delete commits")
struct ClipIndexScrubTests {
    /// One FTS token: a separator would split it.
    private static let sentinel = "z9q4x7m2k8p1v5n3"

    /// A store with enough other text that a scrub takes several steps.
    private func withStore(
        _ body: (GRDBClipboardStore, URL) async throws -> Void
    ) async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-scrub-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try GRDBClipboardStore(directory: dir, passphrase: nil)
        try await importClips(300, sharing: "survivor", into: store)
        try await scrub(store)
        try await body(store, dir)
    }

    private func importClips(
        _ count: Int, sharing term: String, words wordCount: Int = 20,
        into store: GRDBClipboardStore
    ) async throws {
        try await store.importBatch(
            (0..<count).map { index in
                let words = (0..<wordCount).map { String(index * 7919 + $0 * 104_729, radix: 36) }
                return (
                    ClipItem(kind: .text, preview: term, contentHash: "\(term)-\(index)"),
                    .text("\(term) \(words.joined(separator: " "))")
                )
            })
    }

    private func deleteClips(sharing term: String, from store: GRDBClipboardStore) async throws {
        try await store.writer.write {
            try $0.execute(sql: "DELETE FROM clip WHERE preview = ?", arguments: [term])
        }
    }

    /// The smallest merge step, never the shortcut for small histories.
    private func advance(
        _ pass: ClipIndexScrub.Pass?, in store: GRDBClipboardStore
    ) async throws -> ClipIndexScrub.Pass? {
        try await store.writer.write { try ClipIndexScrub.step(pass, reindexLimit: -1, in: $0) }
    }

    private func scrub(_ store: GRDBClipboardStore) async throws {
        var pass = try await advance(nil, in: store)
        while pass != nil { pass = try await advance(pass, in: store) }
        _ = try await store.writer.writeWithoutTransaction { try $0.checkpoint(.passive) }
    }

    private func isPending(_ store: GRDBClipboardStore) async throws -> Bool {
        try await store.writer.read(ClipIndexScrub.isPending)
    }

    /// Skips the first characters: FTS5 omits what a term shares with its neighbor.
    private func residue(
        of term: String = sentinel, in store: GRDBClipboardStore
    ) async throws -> Int {
        try await store.writer.read { db in
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM clip_fts_data WHERE instr(block, ?) > 0",
                arguments: [Data(term.dropFirst(4).utf8)]) ?? 0
        }
    }

    private func checkIntegrity(_ store: GRDBClipboardStore) async throws {
        try await store.writer.write { db in
            try db.execute(
                sql: "INSERT INTO clip_fts(clip_fts, rank) VALUES('integrity-check', 1)")
        }
    }

    @Test("The scrub removes deleted text from the index and the raw database file")
    func removesResidue() async throws {
        try await withStore { store, dir in
            try await importClips(300, sharing: Self.sentinel, into: store)
            _ = try await store.writer.writeWithoutTransaction { try $0.checkpoint(.truncate) }
            try await deleteClips(sharing: Self.sentinel, from: store)
            #expect(try await isPending(store))
            #expect(try await residue(in: store) > 0)

            try await scrub(store)

            #expect(try await !isPending(store))
            #expect(try await residue(in: store) == 0)
            let file = try Data(contentsOf: dir.appendingPathComponent("gancho.sqlite"))
            #expect(!file.contains(Data(Self.sentinel.dropFirst(4).utf8)))
            #expect(
                try await store.search(ClipSearchQuery(text: "survivor"), limit: 10).count == 10)
            try await checkIntegrity(store)
        }
    }

    /// FTS5 moves the older, smaller segments onto the level of one this large. A
    /// plain merge of that level keeps the delete markers, and their terms, for good.
    @Test("Deleting a clip larger than the rest of the index leaves none of its text")
    func removesLargeClip() async throws {
        try await withStore { store, _ in
            try await importClips(1, sharing: Self.sentinel, words: 20_000, into: store)
            try await deleteClips(sharing: Self.sentinel, from: store)
            try await scrub(store)
            #expect(try await residue(in: store) == 0)
            try await checkIntegrity(store)
        }
    }

    @Test("Reopening finishes a scrub that was cut short")
    func resumesAfterKill() async throws {
        try await withStore { store, dir in
            try await importClips(300, sharing: Self.sentinel, into: store)
            try await deleteClips(sharing: Self.sentinel, from: store)
            #expect(try await advance(nil, in: store) != nil)
            #expect(try await residue(in: store) > 0)

            let reopened = try GRDBClipboardStore(directory: dir, passphrase: nil)
            #expect(try await isPending(reopened))
            reopened.startScrubbingDeletedText()
            #expect(await reopened.waitForDeletedTextScrub())
            #expect(try await residue(in: reopened) == 0)
        }
    }

    @Test("A delete during a scrub stays pending until its own text is gone")
    func deleteDuringScrub() async throws {
        try await withStore { store, _ in
            let late = "w3m8v2r6k9p4n1q7"
            try await importClips(300, sharing: Self.sentinel, into: store)
            try await importClips(1, sharing: late, into: store)
            try await deleteClips(sharing: Self.sentinel, from: store)
            let pass = try #require(try await advance(nil, in: store))
            try await deleteClips(sharing: late, from: store)

            // Finish only the first pass.
            try await store.writer.write { db in
                while try ClipIndexScrub.step(pass, reindexLimit: -1, in: db) == pass {}
            }
            #expect(try await isPending(store))

            try await scrub(store)
            #expect(try await residue(in: store) == 0)
            #expect(try await residue(of: late, in: store) == 0)
        }
    }

    @Test("Captures from another store land between steps and do not end the scrub early")
    func capturesDuringScrub() async throws {
        try await withStore { store, dir in
            try await importClips(300, sharing: Self.sentinel, into: store)
            try await deleteClips(sharing: Self.sentinel, from: store)
            let other = try GRDBClipboardStore(directory: dir, passphrase: nil)
            var pass = try await advance(nil, in: store)
            var captures = 0
            while pass != nil {
                if captures < 3 {
                    captures += 1
                    try await importClips(1, sharing: "capture\(captures)", into: other)
                }
                pass = try await advance(pass, in: store)
            }
            #expect(captures == 3)
            #expect(try await residue(in: store) == 0)
            #expect(try await store.search(ClipSearchQuery(text: "capture2"), limit: 9).count == 1)
            try await checkIntegrity(store)
        }
    }

    @Test("Two stores scrubbing at once both finish and leave a sound index")
    func concurrentScrubs() async throws {
        try await withStore { store, dir in
            try await importClips(300, sharing: Self.sentinel, into: store)
            try await deleteClips(sharing: Self.sentinel, from: store)
            let other = try GRDBClipboardStore(directory: dir, passphrase: nil)
            var mine = try await advance(nil, in: store)
            var theirs = try await advance(nil, in: other)
            while mine != nil || theirs != nil {
                if mine != nil { mine = try await advance(mine, in: store) }
                if theirs != nil { theirs = try await advance(theirs, in: other) }
            }
            #expect(try await !isPending(store))
            #expect(try await residue(in: store) == 0)
            try await checkIntegrity(store)
        }
    }

    @Test("An upgraded store starts with a scrub pending for what older versions left")
    func upgradeStartsPending() async throws {
        let store = GRDBClipboardStore(
            writer: try DatabaseQueue(),
            blobs: BlobStore(directory: FileManager.default.temporaryDirectory))
        try store.migrate(upTo: "v37-local-masked-kinds")
        try store.migrate()
        #expect(try await isPending(store))
    }

    @Test("A rolled-back delete leaves the clips and no pending scrub")
    func rollback() async throws {
        struct Refused: Error {}
        try await withStore { store, _ in
            try await importClips(3, sharing: Self.sentinel, into: store)
            await #expect(throws: Refused.self) {
                try await store.writer.write { db in
                    try db.execute(sql: "DELETE FROM clip")
                    throw Refused()
                }
            }
            #expect(try await !isPending(store))
            #expect(try await store.search(ClipSearchQuery(text: Self.sentinel)).count == 3)
        }
    }

    @Test(
        "Only edits that drop indexed text leave a scrub pending, and metadata never reindexes",
        arguments: [
            ("needsUpload = 1, preview = preview", false, false),
            ("title = 'headline'", true, false),
            ("preview = 'other'", true, true),
            ("contentText = 'other'", true, true)
        ])
    func edits(change: String, reindexes: Bool, pending: Bool) async throws {
        try await withStore { store, _ in
            try await importClips(50, sharing: Self.sentinel, into: store)
            let index = "SELECT group_concat(id || hex(block)) FROM clip_fts_data"
            let before = try await store.writer.read { try String.fetchOne($0, sql: index) }
            try await store.writer.write { try $0.execute(sql: "UPDATE clip SET \(change)") }
            let after = try await store.writer.read { try String.fetchOne($0, sql: index) }
            #expect((after != before) == reindexes)
            #expect(try await isPending(store) == pending)
            try await checkIntegrity(store)
        }
    }

    @Test("A running scrubber picks up a delete and does not keep the store alive")
    func runsAfterCommit() async throws {
        try await withStore { store, dir in
            try await importClips(3, sharing: Self.sentinel, into: store)
            weak var writer: (any DatabaseWriter)?
            do {
                let app = try GRDBClipboardStore(directory: dir, passphrase: nil)
                writer = app.writer
                app.startScrubbingDeletedText()
                // Clear the launch pass first, so only the commit can start this one.
                #expect(await app.waitForDeletedTextScrub())
                try await deleteClips(sharing: Self.sentinel, from: app)
                #expect(await app.waitForDeletedTextScrub())
                #expect(try await residue(in: app) == 0)
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while writer != nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(writer == nil)
        }
    }
}
