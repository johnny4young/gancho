import Foundation
import GRDB
import Synchronization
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
        try await ClipIndexScrub.checkpoint(store.writer, through: ClipIndexScrubGate(isOpen: true))
    }

    private func isPending(_ store: GRDBClipboardStore) async throws -> Bool {
        try await store.writer.read(ClipIndexScrub.isPending)
    }

    private func needsMerge(_ store: GRDBClipboardStore) async throws -> Bool {
        try await store.writer.read(ClipIndexScrub.needsMerge)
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

    /// Every step loses the pass, as when no session outlasts one.
    @Test("A scrub interrupted at every step still finishes, and the index stays bounded")
    func repeatedInterruptions() async throws {
        try await withStore { store, dir in
            try await importClips(300, sharing: Self.sentinel, into: store)
            try await deleteClips(sharing: Self.sentinel, from: store)
            let initial = try await indexBytes(store)
            var largest = initial
            var steps = 0
            while try await needsMerge(store), steps < 500 {
                let reopened = try GRDBClipboardStore(directory: dir, passphrase: nil)
                _ = try await advance(nil, in: reopened)
                largest = max(largest, try await indexBytes(reopened))
                steps += 1
            }
            #expect(steps > 5)
            #expect(try await !needsMerge(store))
            #expect(try await residue(in: store) == 0)
            // Fully read input stays until the merge ends, beside its output.
            #expect(largest < initial * 2)
            try await checkIntegrity(store)
        }
    }

    @Test("Interrupted scrubs in two stores catch up with deletes that keep arriving")
    func interruptionsWithNewDeletes() async throws {
        try await withStore { store, dir in
            let other = try GRDBClipboardStore(directory: dir, passphrase: nil)
            try await importClips(300, sharing: Self.sentinel, into: store)
            let late = (0..<10).map { "w3m8v2r6k9p4n1q7\($0)" }
            for term in late { try await importClips(1, sharing: term, into: store) }
            try await deleteClips(sharing: Self.sentinel, from: store)
            let initial = try await indexBytes(store)
            var largest = initial
            for term in late {
                for session in [store, other] {
                    var pass = try await advance(nil, in: session)
                    for _ in 0..<2 { pass = try await advance(pass, in: session) }
                }
                try await deleteClips(sharing: term, from: other)
                largest = max(largest, try await indexBytes(store))
            }
            var steps = 0
            while try await needsMerge(store), steps < 1_000 {
                _ = try await advance(nil, in: steps.isMultiple(of: 2) ? store : other)
                largest = max(largest, try await indexBytes(store))
                steps += 1
            }
            #expect(try await !needsMerge(store))
            for term in late + [Self.sentinel] {
                #expect(try await residue(of: term, in: store) == 0)
            }
            #expect(largest < initial * 2)
            try await checkIntegrity(store)
        }
    }

    @Test("A closed gate keeps the scrub from writing, and closing it stops a running one")
    func closedGate() async throws {
        try await withStore { store, _ in
            try await importClips(300, sharing: Self.sentinel, into: store)
            try await deleteClips(sharing: Self.sentinel, from: store)
            let writer = store.writer
            let gate = ClipIndexScrubGate(isOpen: false)

            let before = try await indexBytes(store)
            await ClipIndexScrubber.drain({ writer }, through: gate, reindexLimit: -1)
            #expect(try await indexBytes(store) == before)

            gate.open()
            store.writer.add(transactionObserver: ClosesGate(gate), extent: .databaseLifetime)
            await ClipIndexScrubber.drain({ writer }, through: gate, reindexLimit: -1)
            #expect(try await indexBytes(store) != before)
            #expect(try await isPending(store))
        }
    }

    @Test("Opening the gate starts the scrub a background launch left pending")
    func openingTheGateWakes() async throws {
        try await withStore { store, _ in
            let gate = ClipIndexScrubGate(isOpen: false)
            store.startScrubbingDeletedText(through: gate)
            try await importClips(3, sharing: Self.sentinel, into: store)
            try await deleteClips(sharing: Self.sentinel, from: store)
            // Past the start delay, so the commit's own wake is spent.
            try await Task.sleep(for: .seconds(3))
            #expect(try await isPending(store))

            gate.open()
            let unrelated = ClipIndexScrubGate(isOpen: true)
            #expect(await store.waitForDeletedTextScrub(waking: unrelated))
        }
    }

    @Test("Waiting for the scrub picks up a delete from another store")
    func waitWakesTheScrub() async throws {
        try await withStore { store, dir in
            let gate = ClipIndexScrubGate(isOpen: true)
            let app = try GRDBClipboardStore(directory: dir, passphrase: nil)
            app.startScrubbingDeletedText(through: gate)
            try await Task.sleep(for: .seconds(3))
            try await importClips(3, sharing: Self.sentinel, into: store)
            try await deleteClips(sharing: Self.sentinel, from: store)
            #expect(await app.waitForDeletedTextScrub(waking: gate))
            #expect(try await residue(in: app) == 0)
        }
    }

    @Test("A closed gate also holds the checkpoint, and the scrub stays pending until it runs")
    func checkpointNeedsTheGate() async throws {
        try await withStore { store, dir in
            try await importClips(300, sharing: Self.sentinel, into: store)
            _ = try await store.writer.writeWithoutTransaction { try $0.checkpoint(.truncate) }
            try await deleteClips(sharing: Self.sentinel, from: store)
            var pass = try await advance(nil, in: store)
            while pass != nil { pass = try await advance(pass, in: store) }
            let file = dir.appendingPathComponent("gancho.sqlite")
            let term = Data(Self.sentinel.dropFirst(4).utf8)
            let gate = ClipIndexScrubGate(isOpen: false)

            try await ClipIndexScrub.checkpoint(store.writer, through: gate)
            #expect(try Data(contentsOf: file).contains(term))
            #expect(try await isPending(store))

            gate.open()
            try await ClipIndexScrub.checkpoint(store.writer, through: gate)
            #expect(try !Data(contentsOf: file).contains(term))
            #expect(try await !isPending(store))
        }
    }

    @Test("A gate that closes while the checkpoint reads its count still holds it")
    func gateClosesBeforeTheCheckpoint() async throws {
        try await withStore { store, _ in
            try await importClips(3, sharing: Self.sentinel, into: store)
            try await deleteClips(sharing: Self.sentinel, from: store)
            var pass = try await advance(nil, in: store)
            while pass != nil { pass = try await advance(pass, in: store) }
            let gate = ClipIndexScrubGate(isOpen: true)
            try await store.writer.writeWithoutTransaction { db in
                db.trace { if "\($0)".hasPrefix("SELECT merged") { gate.close() } }
            }

            try await ClipIndexScrub.checkpoint(store.writer, through: gate)
            #expect(!gate.isOpen)
            #expect(try await isPending(store))
        }
    }

    @Test("A checkpoint a reader holds back leaves the scrub pending")
    func partialCheckpoint() async throws {
        try await withStore { store, _ in
            let gate = ClipIndexScrubGate(isOpen: true)
            let pool = try #require(store.writer as? DatabasePool)
            var snapshot: DatabaseSnapshotPool? = try pool.makeSnapshotPool()
            try await importClips(3, sharing: Self.sentinel, into: store)
            try await deleteClips(sharing: Self.sentinel, from: store)
            var pass = try await advance(nil, in: store)
            while pass != nil { pass = try await advance(pass, in: store) }

            // A commit would wake the scrub again, past its limit of failures.
            let commits = CountsCommits()
            pool.add(transactionObserver: commits)
            await #expect(throws: DatabaseError.self) {
                _ = try await ClipIndexScrub.advance(nil, in: pool, through: gate)
            }
            #expect(commits.count.withLock { $0 } == 0)
            #expect(try await isPending(store))

            withExtendedLifetime(snapshot) {}
            snapshot = nil
            try await ClipIndexScrub.checkpoint(pool, through: gate)
            #expect(try await !isPending(store))
        }
    }

    @Test("A session that finds an interrupted merge over little text reindexes instead")
    func interruptedThenCleared() async throws {
        try await withStore { store, _ in
            try await importClips(300, sharing: Self.sentinel, into: store)
            try await deleteClips(sharing: Self.sentinel, from: store)
            #expect(try await advance(nil, in: store) != nil)
            try await deleteClips(sharing: "survivor", from: store)

            let next = try await store.writer.write { try ClipIndexScrub.step(nil, in: $0) }
            #expect(next == nil)
            #expect(try await !needsMerge(store))
            #expect(try await residue(in: store) == 0)
            try await checkIntegrity(store)
        }
    }

    @Test("A retention pass that purges nothing still wakes the scrub")
    func idlePurgeWakes() async throws {
        try await withStore { store, dir in
            let app = try GRDBClipboardStore(directory: dir, passphrase: nil)
            app.startScrubbingDeletedText(through: ClipIndexScrubGate(isOpen: true))
            try await Task.sleep(for: .seconds(3))
            try await importClips(3, sharing: Self.sentinel, into: store)
            try await deleteClips(sharing: Self.sentinel, from: store)

            let summary = try await RetentionEngine(store: app).runPurge(policy: RetentionPolicy())
            #expect(summary.totalRowsPurged == 0)
            let unrelated = ClipIndexScrubGate(isOpen: true)
            #expect(await app.waitForDeletedTextScrub(waking: unrelated))
        }
    }

    private final class CountsCommits: TransactionObserver, Sendable {
        let count = Mutex(0)
        func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { false }
        func databaseDidChange(with event: DatabaseEvent) {}
        func databaseDidCommit(_ db: Database) { count.withLock { $0 += 1 } }
        func databaseDidRollback(_ db: Database) {}
    }

    private final class ClosesGate: TransactionObserver {
        private let gate: ClipIndexScrubGate
        init(_ gate: ClipIndexScrubGate) { self.gate = gate }
        func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { false }
        func databaseDidChange(with event: DatabaseEvent) {}
        func databaseDidCommit(_ db: Database) { gate.close() }
        func databaseDidRollback(_ db: Database) {}
    }

    private func indexBytes(_ store: GRDBClipboardStore) async throws -> Int {
        try await store.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT SUM(LENGTH(block)) FROM clip_fts_data") ?? 0
        }
    }

}

extension ClipIndexScrubTests {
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
                let merged = "SELECT merged FROM clip_fts_scrub"
                let before = try Int.fetchOne(db, sql: merged)
                while try Int.fetchOne(db, sql: merged) == before {
                    _ = try ClipIndexScrub.step(pass, reindexLimit: -1, in: db)
                }
            }
            #expect(try await isPending(store))
            #expect(try await residue(of: late, in: store) > 0)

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
            #expect(try await !needsMerge(store))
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

    /// Stores opened by unreleased builds of this migration, under other identifiers.
    @Test(
        "A store left by an unreleased build repairs itself to the released schema",
        arguments: [
            // Two columns, stopped inside a pass.
            (
                "v38-fts-scrub",
                """
                CREATE TABLE clip_fts_scrub(deletions INTEGER NOT NULL, scrubbed INTEGER NOT NULL);
                INSERT INTO clip_fts_scrub VALUES (5, 1);
                INSERT INTO clip_fts(clip_fts, rank) VALUES('automerge', 0);
                INSERT INTO clip_fts(clip_fts, rank) VALUES('merge', -1);
                """
            ),
            (
                "v38-fts-scrub",
                """
                CREATE TABLE clip_fts_scrub(
                    deletions INTEGER NOT NULL, scrubbed INTEGER NOT NULL, merging INTEGER);
                INSERT INTO clip_fts_scrub VALUES (5, 1, 4);
                """
            ),
            // Before the scrub: FTS5 secure-delete.
            (
                "v38-fts-secure-delete",
                """
                INSERT INTO clip_fts(clip_fts, rank) VALUES('secure-delete', 1);
                DROP TRIGGER __clip_fts_au;
                """
            )
        ])
    func repairsUnreleasedShapes(identifier: String, shape: String) async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-scrub-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            let old = GRDBClipboardStore(
                writer: try DatabasePool(path: dir.appendingPathComponent("gancho.sqlite").path),
                blobs: BlobStore(directory: dir.appendingPathComponent("blobs")))
            try old.migrate(upTo: "v37-local-masked-kinds")
            try await importClips(20, sharing: "survivor", into: old)
            try await importClips(20, sharing: Self.sentinel, into: old)
            try await deleteClips(sharing: Self.sentinel, from: old)
            try await old.writer.write { db in
                try db.execute(sql: shape)
                try db.execute(
                    sql: "INSERT INTO grdb_migrations VALUES (?)", arguments: [identifier])
            }
        }

        let store = try GRDBClipboardStore(directory: dir, passphrase: nil)
        #expect(try await isPending(store))
        try await scrub(store)
        #expect(try await !isPending(store))
        #expect(try await residue(in: store) == 0)
        try await checkIntegrity(store)

        let fresh = GRDBClipboardStore(
            writer: try DatabaseQueue(), blobs: store.blobsForMaintenance)
        try fresh.migrate()
        for query in [
            "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY name",
            "SELECT k || '=' || v FROM clip_fts_config WHERE k <> 'version' ORDER BY k"
        ] {
            let repaired = try await store.writer.read { try String.fetchAll($0, sql: query) }
            let expected = try await fresh.writer.read { try String.fetchAll($0, sql: query) }
            #expect(repaired == expected)
        }
    }
}
