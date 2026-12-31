import Foundation
import GRDB

/// Removes the terms of deleted and replaced clip text from the FTS5 index.
///
/// FTS5 only marks deleted terms; they leave when the segments holding them merge,
/// which can take seconds on a large history. So the merge runs after the change
/// commits, in short transactions. The `clip` triggers count each change that leaves
/// terms behind inside its own transaction, whichever process makes it.
enum ClipIndexScrub {
    struct Pass: Equatable, Sendable {
        /// The deletion count this pass covers.
        var deletions: Int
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

    /// One short step, starting a pass when `pass` is nil. Returns the pass to
    /// continue, or nil when nothing is left.
    static func step(
        _ pass: Pass?, reindexLimit: Int = reindexLimit, in db: Database
    ) throws -> Pass? {
        if let pass {
            if try merge(pages: pass.pages, in: db) { return pass }
            try finish(pass.deletions, in: db)
        }
        guard try isPending(db),
            let deletions = try Int.fetchOne(db, sql: "SELECT deletions FROM clip_fts_scrub")
        else { return nil }
        if try liveTextFits(reindexLimit, in: db) || !startMerge(in: db) {
            try db.execute(sql: "INSERT INTO clip_fts(clip_fts) VALUES('rebuild')")
            try finish(deletions, in: db)
            return nil
        }
        return Pass(deletions: deletions)
    }

    static func advance(_ pass: Pass?, in writer: any DatabaseWriter) async throws -> Pass? {
        if pass == nil, try await !writer.read(isPending) { return nil }
        let start = ContinuousClock.now
        var next = try await writer.write { try step(pass, in: $0) }
        if let pages = next?.pages {
            let isQuick = ContinuousClock.now - start < stepTarget
            next?.pages = isQuick ? min(pages * 2, 4096) : max(pages / 2, 1)
        } else {
            // The main file keeps the old pages until a checkpoint overwrites them.
            _ = try? await writer.writeWithoutTransaction { try $0.checkpoint(.passive) }
        }
        return next
    }

    /// Later deletions stay pending: the finished merge did not cover them.
    private static func finish(_ deletions: Int, in db: Database) throws {
        try db.execute(
            sql: "UPDATE clip_fts_scrub SET scrubbed = MAX(scrubbed, ?)", arguments: [deletions])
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
            // Pending while `deletions` is ahead of `scrubbed`. It starts pending so
            // the first launch also clears what earlier versions left.
            //
            // The triggers replace GRDB's under the same names, so GRDB can still
            // drop them. GRDB's update trigger reindexes on every clip update.
            try db.execute(
                sql: """
                    CREATE TABLE clip_fts_scrub(
                        deletions INTEGER NOT NULL, scrubbed INTEGER NOT NULL);
                    INSERT INTO clip_fts_scrub VALUES (1, 0);

                    DROP TRIGGER __clip_fts_ad;
                    CREATE TRIGGER __clip_fts_ad AFTER DELETE ON clip BEGIN
                        INSERT INTO clip_fts(clip_fts, rowid, title, preview, contentText)
                        VALUES('delete', old.rowid, old.title, old.preview, old.contentText);
                        UPDATE clip_fts_scrub SET deletions = deletions + 1;
                    END;

                    DROP TRIGGER __clip_fts_au;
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

/// Runs the scrub while the store is open: at launch and after every commit of this
/// process, which also picks up what other processes left. The writer connection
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

    init(writer: any DatabaseWriter) {
        let (stream, continuation) = AsyncStream<Void>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        commits = continuation
        continuation.yield()
        Task.detached(priority: .utility) { [weak writer] in
            for await _ in stream {
                try? await Task.sleep(for: Self.startDelay)
                var pass: ClipIndexScrub.Pass?
                var failures = 0
                repeat {
                    do {
                        guard let writer else { return }
                        pass = try await ClipIndexScrub.advance(pass, in: writer)
                        failures = 0
                    } catch {
                        // Busy or suspended. The count stays pending, so giving up
                        // only waits for the next commit or launch.
                        failures += 1
                    }
                    try? await Task.sleep(for: failures == 0 ? Self.stepGap : Self.retryDelay)
                } while failures == 0 ? pass != nil : failures < Self.maxFailures
            }
        }
    }

    deinit { commits.finish() }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { false }
    func databaseDidChange(with event: DatabaseEvent) {}
    func databaseDidCommit(_ db: Database) { commits.yield() }
    func databaseDidRollback(_ db: Database) {}
}

extension GRDBClipboardStore {
    /// Only the app calls this. Extensions and the CLI leave the work recorded for it.
    public func startScrubbingDeletedText() {
        writer.add(
            transactionObserver: ClipIndexScrubber(writer: writer), extent: .databaseLifetime)
    }

    /// Waits for deleted text to leave the search index and returns whether it did
    /// before `timeout`. For iOS background windows, where the store is suspended as
    /// soon as work ends.
    @discardableResult
    public func waitForDeletedTextScrub(timeout: Duration = .seconds(20)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while (try? await writer.read(ClipIndexScrub.isPending)) != false {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return true
    }
}
