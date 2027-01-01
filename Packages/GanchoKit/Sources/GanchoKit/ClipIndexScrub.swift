import Foundation
import GRDB
import Synchronization

/// Removes the terms of deleted and replaced clip text from the FTS5 index.
///
/// FTS5 only marks deleted terms; they leave when the segments holding them merge,
/// which can take seconds on a large history. So the merge runs after the change
/// commits, in short transactions. The `clip` triggers count each change that leaves
/// terms behind inside its own transaction, whichever process makes it. A started
/// pass is recorded too, so an interrupted one continues instead of starting over.
enum ClipIndexScrub {
    struct Pass: Equatable, Sendable {
        /// Index pages the next step may write. A step also reads past deleted rows,
        /// so it starts small and follows the measured time.
        var pages = 1
    }

    /// Below this much text, indexing it again is quicker than merging.
    static let reindexLimit = 1_000_000
    private static let stepTarget = Duration.milliseconds(150)

    static func isPending(_ db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT deletions > scrubbed FROM clip_fts_scrub") ?? false
    }

    /// False once the index holds no deleted terms, even if the main file still does.
    static func needsMerge(_ db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT deletions > merged FROM clip_fts_scrub") ?? false
    }

    /// One short step of the recorded pass, or of a new one. Returns the pace for the
    /// next step, or nil when nothing is left. A lost `pass` only resets that pace.
    static func step(
        _ pass: Pass?, reindexLimit: Int = reindexLimit, in db: Database
    ) throws -> Pass? {
        guard try needsMerge(db) else { return nil }
        // Starting another merge over an unfinished one would add its half-written
        // output to the new input, so the index would grow with every interruption.
        let isMerging =
            try Bool.fetchOne(db, sql: "SELECT merging IS NOT NULL FROM clip_fts_scrub") ?? false
        // A session checks once: the history may have been cleared since the last one.
        if pass == nil || !isMerging, try liveTextFits(reindexLimit, in: db) {
            try reindex(db)
            return nil
        }
        if isMerging {
            let pass = pass ?? Pass()
            if try merge(pages: pass.pages, in: db) { return pass }
            // Later deletions stay pending: this merge did not cover them.
            try db.execute(sql: "UPDATE clip_fts_scrub SET merged = merging, merging = NULL")
            try setAutomerge(4, in: db)
            guard try needsMerge(db) else { return nil }
        }
        try db.execute(sql: "UPDATE clip_fts_scrub SET merging = deletions")
        guard try startMerge(in: db) else {
            try reindex(db)
            return nil
        }
        return Pass()
    }

    static func advance(
        _ pass: Pass?, reindexLimit: Int = reindexLimit, in writer: any DatabaseWriter,
        through gate: ClipIndexScrubGate
    ) async throws -> Pass? {
        // Any write transaction wakes the scrub again, even an empty one, so a
        // checkpoint being tried again must not open one.
        guard try await writer.read(needsMerge) else {
            if try await writer.read(isPending) { try await checkpoint(writer, through: gate) }
            return nil
        }
        let start = ContinuousClock.now
        var next = try await writer.write {
            try step(pass, reindexLimit: reindexLimit, in: $0)
        }
        if let pages = next?.pages {
            let isQuick = ContinuousClock.now - start < stepTarget
            next?.pages = isQuick ? min(pages * 2, 4096) : max(pages / 2, 1)
        } else {
            try await checkpoint(writer, through: gate)
        }
        return next
    }

    /// The main file keeps the old pages until a checkpoint overwrites them, so the
    /// scrub stays pending until one has copied the whole WAL. A reader can hold it
    /// back, and suspending the store interrupts it; both throw, to be tried again.
    ///
    /// GRDB lets a checkpoint start on a suspended database, so this checks the gate,
    /// which closes before the interrupt is sent. No statement may run in between:
    /// starting one clears a pending interrupt.
    static func checkpoint(
        _ writer: any DatabaseWriter, through gate: ClipIndexScrubGate
    ) async throws {
        try await writer.writeWithoutTransaction { db in
            guard
                let merged = try Int.fetchOne(
                    db, sql: "SELECT merged FROM clip_fts_scrub WHERE merged > scrubbed"),
                gate.isOpen
            else { return }
            let wal = try db.checkpoint(.passive)
            guard wal.checkpointedFrameCount == wal.walFrameCount else {
                throw DatabaseError(resultCode: .SQLITE_BUSY)
            }
            try db.execute(
                sql: "UPDATE clip_fts_scrub SET scrubbed = MAX(scrubbed, ?)", arguments: [merged])
        }
    }

    private static func reindex(_ db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO clip_fts(clip_fts) VALUES('rebuild');
                UPDATE clip_fts_scrub SET merged = deletions, merging = NULL;
                """)
        try setAutomerge(4, in: db)
    }

    /// 4 is the FTS5 default. It is 0 during a pass, or each capture would run a
    /// long stretch of this merge inside its own transaction.
    private static func setAutomerge(_ segments: Int, in db: Database) throws {
        try db.execute(
            sql: "INSERT INTO clip_fts(clip_fts, rank) VALUES('automerge', ?)",
            arguments: [segments])
    }

    /// Stops reading as soon as the answer is no, so it stays quick on a large history.
    private static func liveTextFits(_ limit: Int, in db: Database) throws -> Bool {
        let sizes = try Int.fetchCursor(
            db,
            sql: """
                SELECT octet_length(title) + octet_length(preview)
                    + IFNULL(octet_length(contentText), 0) FROM clip
                """)
        var total = 0
        while let size = try sizes.next() {
            total += size
            if total > limit { return false }
        }
        return true
    }

    /// Starts one merge of every segment into the last level, the only place where
    /// FTS5 drops delete markers. A negative count does that unless all segments
    /// share a level or already merge; the empty segments rule both out. False when
    /// the merge is already over: an index of a few pages gives no such guarantee.
    private static func startMerge(in db: Database) throws -> Bool {
        try setAutomerge(0, in: db)
        for _ in 0..<2 {
            try db.execute(
                sql: """
                    INSERT INTO clip_fts(rowid, title, preview, contentText)
                    VALUES(-1, 'x', '', '');
                    INSERT INTO clip_fts(clip_fts, rowid, title, preview, contentText)
                    VALUES('delete', -1, 'x', '', '');
                    """)
            try merge(pages: -1, in: db)
        }
        return try merge(pages: 1, in: db)
    }

    /// False when there was nothing to merge: FTS5 then changes at most one row.
    @discardableResult
    private static func merge(pages: Int, in db: Database) throws -> Bool {
        let before = db.totalChangesCount
        try db.execute(
            sql: "INSERT INTO clip_fts(clip_fts, rank) VALUES('merge', ?)", arguments: [pages])
        return db.totalChangesCount - before >= 2
    }
}

extension ClipIndexScrub {
    static func registerMigration(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration(GanchoDatabaseMigrator.Identifier.ftsScrub.rawValue) { db in
            // Each column holds the deletion count a stage has reached: recorded,
            // being merged, out of the index and out of the main file. It starts
            // pending so the first launch also clears what earlier versions left.
            //
            // Unreleased builds left other shapes of this table and these triggers,
            // and FTS5 options of their own, so this replaces whatever is there.
            //
            // The triggers replace GRDB's under the same names, so GRDB can still
            // drop them. GRDB's update trigger reindexes on every clip update.
            try db.execute(
                sql: """
                    INSERT INTO clip_fts(clip_fts, rank) VALUES('secure-delete', 0);
                    INSERT INTO clip_fts(clip_fts, rank) VALUES('automerge', 4);

                    DROP TABLE IF EXISTS clip_fts_scrub;
                    CREATE TABLE clip_fts_scrub(
                        deletions INTEGER NOT NULL, merging INTEGER,
                        merged INTEGER NOT NULL, scrubbed INTEGER NOT NULL);
                    INSERT INTO clip_fts_scrub VALUES (1, NULL, 0, 0);

                    DROP TRIGGER IF EXISTS __clip_fts_ad;
                    CREATE TRIGGER __clip_fts_ad AFTER DELETE ON clip BEGIN
                        INSERT INTO clip_fts(clip_fts, rowid, title, preview, contentText)
                        VALUES('delete', old.rowid, old.title, old.preview, old.contentText);
                        UPDATE clip_fts_scrub SET deletions = deletions + 1;
                    END;

                    DROP TRIGGER IF EXISTS __clip_fts_au;
                    CREATE TRIGGER __clip_fts_au
                    AFTER UPDATE OF title, preview, contentText ON clip
                    WHEN old.title IS NOT new.title OR old.preview IS NOT new.preview
                        OR old.contentText IS NOT new.contentText
                    BEGIN
                        INSERT INTO clip_fts(clip_fts, rowid, title, preview, contentText)
                        VALUES('delete', old.rowid, old.title, old.preview, old.contentText);
                        INSERT INTO clip_fts(rowid, title, preview, contentText)
                        VALUES (new.rowid, new.title, new.preview, new.contentText);
                        -- Filling in an empty column, such as a first title, drops no text.
                        UPDATE clip_fts_scrub SET deletions = deletions + 1
                        WHERE (old.title <> '' AND old.title IS NOT new.title)
                            OR (old.preview <> '' AND old.preview IS NOT new.preview)
                            OR (old.contentText <> '' AND old.contentText IS NOT new.contentText);
                    END;
                    """)
        }
    }
}

/// Whether the scrub may write now, and what wakes it.
///
/// iOS kills a process it suspends while holding a lock on the shared database. So
/// there the scrub runs only between `DatabaseSuspension.resume()` and `suspend()`,
/// and never in a background launch that opens the store without either.
final class ClipIndexScrubGate: Sendable {
    #if os(iOS)
        static let shared = ClipIndexScrubGate(isOpen: false)
    #else
        static let shared = ClipIndexScrubGate(isOpen: true)
    #endif

    private struct State {
        var isOpen: Bool
        var wakes: [UUID: AsyncStream<Void>.Continuation] = [:]
    }
    private let state: Mutex<State>

    init(isOpen: Bool) { state = Mutex(State(isOpen: isOpen)) }

    var isOpen: Bool { state.withLock { $0.isOpen } }

    func open() {
        state.withLock { $0.isOpen = true }
        wake()
    }

    func close() { state.withLock { $0.isOpen = false } }

    /// Picks up work recorded by another store or process, or left after failures.
    func wake() {
        for continuation in state.withLock({ Array($0.wakes.values) }) { continuation.yield() }
    }

    fileprivate func register(_ wake: AsyncStream<Void>.Continuation) -> UUID {
        let id = UUID()
        state.withLock { $0.wakes[id] = wake }
        return id
    }

    fileprivate func unregister(_ id: UUID) { state.withLock { $0.wakes[id] = nil } }
}

/// Runs the scrub while the store is open and the gate allows it: at launch, after
/// every commit of this process and when the gate wakes it. The writer connection
/// owns it, so it ends with the store.
final class ClipIndexScrubber: TransactionObserver, Sendable {
    /// Coalesces a burst of deletions into one pass.
    private static let startDelay = Duration.seconds(1)
    /// SQLite's busy handler polls at least every 100 ms, so a waiting process
    /// always gets the lock between two steps.
    private static let stepGap = Duration.milliseconds(110)
    private static let retryDelay = Duration.seconds(2)
    private static let maxFailures = 5

    private let commits: AsyncStream<Void>.Continuation
    private let gate: ClipIndexScrubGate
    private let wakeID: UUID

    init(writer: any DatabaseWriter, gate: ClipIndexScrubGate) {
        let (stream, continuation) = AsyncStream<Void>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        commits = continuation
        self.gate = gate
        wakeID = gate.register(continuation)
        continuation.yield()
        Task.detached(priority: .utility) { [weak writer] in
            for await _ in stream {
                try? await Task.sleep(for: Self.startDelay)
                await Self.drain({ [weak writer] in writer }, through: gate)
            }
        }
    }

    deinit {
        gate.unregister(wakeID)
        commits.finish()
    }

    /// Steps until nothing is pending, the gate closes or the store goes away. It asks
    /// for the store each time, so it never keeps one open.
    static func drain(
        _ store: @Sendable () -> (any DatabaseWriter)?, through gate: ClipIndexScrubGate,
        reindexLimit: Int = ClipIndexScrub.reindexLimit
    ) async {
        var pass: ClipIndexScrub.Pass?
        var failures = 0
        repeat {
            do {
                guard gate.isOpen, let writer = store() else { return }
                pass = try await ClipIndexScrub.advance(
                    pass, reindexLimit: reindexLimit, in: writer, through: gate)
                failures = 0
            } catch {
                // Busy or suspended. The count stays pending, so giving up only
                // waits for the next wake.
                failures += 1
            }
            try? await Task.sleep(for: failures == 0 ? stepGap : retryDelay)
        } while failures == 0 ? pass != nil : failures < maxFailures
    }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { false }
    func databaseDidChange(with event: DatabaseEvent) {}
    func databaseDidCommit(_ db: Database) { commits.yield() }
    func databaseDidRollback(_ db: Database) {}
}

extension GRDBClipboardStore {
    /// Only the app calls this. Extensions and the CLI leave the work recorded for it.
    public func startScrubbingDeletedText() { startScrubbingDeletedText(through: .shared) }

    func startScrubbingDeletedText(through gate: ClipIndexScrubGate) {
        writer.add(
            transactionObserver: ClipIndexScrubber(writer: writer, gate: gate),
            extent: .databaseLifetime)
    }

    /// Waits for deleted text to leave the search index and returns whether it did
    /// before `timeout`. For iOS background windows, where the store is suspended as
    /// soon as work ends.
    @discardableResult
    public func waitForDeletedTextScrub(timeout: Duration = .seconds(20)) async -> Bool {
        await waitForDeletedTextScrub(timeout: timeout, waking: .shared)
    }

    func waitForDeletedTextScrub(
        timeout: Duration = .seconds(20), waking gate: ClipIndexScrubGate
    ) async -> Bool {
        // Deletes from another store or process have not woken the scrub.
        gate.wake()
        let deadline = ContinuousClock.now + timeout
        while (try? await writer.read(ClipIndexScrub.isPending)) != false {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return true
    }
}
