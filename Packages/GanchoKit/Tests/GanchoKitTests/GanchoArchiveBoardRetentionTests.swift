import CryptoKit
import Foundation
import GRDB
import Testing

@_spi(GanchoInternal) @testable import GanchoKit

@Suite("Portable archive v2 — boards, retention protection, and sync hygiene")
struct GanchoArchiveBoardRetentionTests {
    let now = Date(timeIntervalSince1970: 1_760_000_000)

    private func makeStore() throws -> GRDBClipboardStore {
        let store = GRDBClipboardStore(
            writer: try DatabaseQueue(),
            blobs: BlobStore(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("arch-v2-\(UUID().uuidString)")))
        try store.migrate()
        return store
    }

    private func tempArchiveDir() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-v2-\(UUID().uuidString).ganchoarchive")
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func writeV1Archive(rows: [ClipRow], to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let clipsData = try encoder.encode(rows)
        try clipsData.write(to: directory.appendingPathComponent("clips.json"))
        let manifest = GanchoArchive.Manifest(
            version: 1, exportedAt: now, clipCount: rows.count,
            checksums: ["clips.json": sha256(clipsData)])
        let manifestEncoder = JSONEncoder()
        manifestEncoder.dateEncodingStrategy = .iso8601
        manifestEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try manifestEncoder.encode(manifest)
            .write(to: directory.appendingPathComponent("manifest.json"))
    }

    private func makeRow(
        id: UUID = UUID(),
        preview: String,
        age: TimeInterval = 60,
        kind: ClipContentKind = .text,
        isPinned: Bool = false,
        isSnippet: Bool = false,
        isSensitive: Bool = false,
        isArchived: Bool = false,
        expiresAt: Date? = nil,
        sourceDeviceName: String? = "Source Mac"
    ) -> ClipRow {
        var row = ClipRow(
            item: ClipItem(
                id: id,
                createdAt: now.addingTimeInterval(-age),
                updatedAt: now.addingTimeInterval(-age),
                kind: kind,
                preview: preview,
                contentHash: "hash-\(preview)",
                sourceDeviceName: sourceDeviceName,
                isPinned: isPinned,
                isSensitive: isSensitive,
                expiresAt: expiresAt))
        row.contentText = preview
        row.isSnippet = isSnippet
        row.isArchived = isArchived
        return row
    }

    @Test("v2 export preserves user boards and Favorites so old board clips survive retention")
    func v2BoardsSurviveRetentionPurge() async throws {
        let source = try makeStore()
        let workBoard = try await source.createPinboard(name: "Work", sfSymbol: "briefcase")
        try await source.updateBoardIdentity(id: workBoard.id, colorHex: "#2F80ED", emoji: "💼")
        let oldClip = ClipItem(
            createdAt: now.addingTimeInterval(-400 * 86_400),
            preview: "old board clip", contentHash: "h-old-board")
        try await source.insert(oldClip, content: .text("old board clip"))
        try await source.assign(clipID: oldClip.id, toBoard: workBoard.id)
        try await source.assign(clipID: oldClip.id, toBoard: Pinboard.favoritesID)

        let dir = tempArchiveDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let manifest = try await GanchoArchive.export(from: source, to: dir)
        #expect(manifest.version == 2)
        #expect(manifest.boardCount == 2)
        #expect(manifest.membershipCount == 2)

        let target = try makeStore()
        let inspection = try await GanchoArchive.inspectRestore(
            from: dir, into: target, policy: RetentionPolicy(global: .year), now: now)
        #expect(inspection.archiveVersion == 2)
        #expect(inspection.atRiskProtectable == 0)
        #expect(inspection.boardsInArchive == 2)

        let summary = try await GanchoArchive.restore(from: dir, into: target)
        #expect(summary.inserted == 1)
        #expect(summary.boardsCreated == 1)

        let purged = try await RetentionEngine(store: target)
            .runPurge(policy: RetentionPolicy(global: .year), now: now)
        #expect(purged.totalRowsPurged == 0)
        #expect(try await target.count() == 1)

        let boards = try await target.pinboards()
        let restoredWork = try #require(boards.first { $0.name == "Work" })
        #expect(restoredWork.id == workBoard.id)
        #expect(restoredWork.colorHex == "#2F80ED")
        #expect(restoredWork.emoji == "💼")
        let boardIDs = try await target.boardIDs(forClip: oldClip.id)
        #expect(boardIDs == Set([workBoard.id, Pinboard.favoritesID]))
    }

    @Test("v1 archive inspection matches RetentionEngine.runPurge and distinguishes never policy")
    func v1InspectionMatchesRetentionPurge() async throws {
        let dir = tempArchiveDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let rows = [
            makeRow(preview: "old-by-window", age: 400 * 86_400),
            makeRow(preview: "old-by-window-dup", age: 400 * 86_400),
            makeRow(
                preview: "expired-explicit", age: 60, expiresAt: now.addingTimeInterval(-10)),
            makeRow(preview: "expired-secret", age: 900, isSensitive: true),
            makeRow(preview: "pinned-old", age: 400 * 86_400, isPinned: true),
            makeRow(preview: "fresh", age: 60)
        ]
        var intraArchiveRows = rows
        intraArchiveRows[1].contentHash = rows[0].contentHash
        try writeV1Archive(rows: intraArchiveRows, to: dir)

        let target = try makeStore()
        let yearPolicy = RetentionPolicy(global: .year)
        let yearInspection = try await GanchoArchive.inspectRestore(
            from: dir, into: target, policy: yearPolicy, now: now)
        #expect(yearInspection.archiveVersion == 1)
        #expect(yearInspection.totalClips == 6)
        #expect(yearInspection.newClips == 5)
        #expect(yearInspection.duplicateClips == 1)
        #expect(yearInspection.boardsInArchive == 0)
        #expect(yearInspection.atRiskByWindow == 1)
        #expect(yearInspection.atRiskByExplicitExpiry == 1)
        #expect(yearInspection.atRiskBySensitive == 1)
        #expect(yearInspection.atRiskProtectable == 2)

        let neverInspection = try await GanchoArchive.inspectRestore(
            from: dir, into: target, policy: RetentionPolicy(global: .never), now: now)
        #expect(neverInspection.atRiskByWindow == 0)
        #expect(neverInspection.atRiskByExplicitExpiry == 1)
        #expect(neverInspection.atRiskBySensitive == 1)
        #expect(neverInspection.atRiskProtectable == 1)

        // Verify parity with actual restore + runPurge.
        _ = try await GanchoArchive.restore(from: dir, into: target)
        let purge = try await RetentionEngine(store: target)
            .runPurge(policy: yearPolicy, now: now)
        #expect(purge.byGlobalWindow == yearInspection.atRiskByWindow)
        #expect(purge.expiredByOwnDate == yearInspection.atRiskByExplicitExpiry)
        #expect(purge.sensitiveExpired == yearInspection.atRiskBySensitive)
    }

    @Test("Restoring with Restored board or pin protects window and explicit-expiry clips")
    func protectionOptionsSaveAtRiskClips() async throws {
        let dir = tempArchiveDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeV1Archive(
            rows: [
                makeRow(preview: "old-window", age: 400 * 86_400),
                makeRow(
                    preview: "old-explicit", age: 120, expiresAt: now.addingTimeInterval(-5)),
                makeRow(preview: "fresh", age: 30)
            ],
            to: dir)

        let policy = RetentionPolicy(global: .year)

        // Option 1: "Restored" board (even when already above Free board ceiling of 3).
        let boardTarget = try makeStore()
        for idx in 1...PinLimits.freeMaxPinboards {
            _ = try await boardTarget.createPinboard(name: "Existing \(idx)")
        }
        let boardSummary = try await GanchoArchive.restore(
            from: dir, into: boardTarget,
            protection: .putAtRiskInBoard(name: "Restored"),
            policy: policy, now: now)
        #expect(boardSummary.inserted == 3)
        #expect(boardSummary.boardsCreated == 1)

        let boardPurge = try await RetentionEngine(store: boardTarget)
            .runPurge(policy: policy, now: now)
        #expect(boardPurge.totalRowsPurged == 0)
        #expect(try await boardTarget.count() == 3)
        let restoredBoard = try #require(
            try await boardTarget.pinboards().first { $0.name == "Restored" })
        #expect(restoredBoard.sfSymbol == "arrow.counterclockwise")
        #expect(try await boardTarget.count(inBoard: restoredBoard.id) == 2)

        // Option 2: Pin at-risk clips (even above Free pin ceiling).
        let pinTarget = try makeStore()
        let pinSummary = try await GanchoArchive.restore(
            from: dir, into: pinTarget, protection: .pinAtRisk, policy: policy, now: now)
        #expect(pinSummary.inserted == 3)
        #expect(pinSummary.boardsCreated == 0)

        let pinPurge = try await RetentionEngine(store: pinTarget)
            .runPurge(policy: policy, now: now)
        #expect(pinPurge.totalRowsPurged == 0)
        #expect(try await pinTarget.count() == 3)
        #expect(try await pinTarget.pinnedCount() == 2)
    }

    @Test("Restoring clears isArchived on new clips and on duplicates that take newer curation")
    func restoreClearsIsArchived() async throws {
        let dir = tempArchiveDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let source = try makeStore()
        let board = try await source.createPinboard(name: "Archive Board")
        let newClip = ClipItem(preview: "archived-new", contentHash: "h-arch-new")
        let pinDupClip = ClipItem(
            preview: "archived-pin-dup", contentHash: "h-arch-pin", isPinned: true)
        let boardDupClip = ClipItem(preview: "archived-board-dup", contentHash: "h-arch-board")
        for clip in [newClip, pinDupClip, boardDupClip] {
            try await source.insert(clip, content: .text(clip.preview))
        }
        try await source.assign(clipID: boardDupClip.id, toBoard: board.id)
        try await source.writer.write { db in
            try db.execute(
                sql: "UPDATE clip SET isArchived = 1 WHERE id = ?",
                arguments: [newClip.id.uuidString])
        }
        try await GanchoArchive.export(from: source, to: dir)

        let target = try makeStore()
        // Pre-seed unpinned, archived duplicates in the target store.
        let localPinDup = ClipItem(
            preview: "archived-pin-dup", contentHash: "h-arch-pin", isPinned: false)
        let localBoardDup = ClipItem(preview: "archived-board-dup", contentHash: "h-arch-board")
        try await target.insert(localPinDup, content: .text(localPinDup.preview))
        try await target.insert(localBoardDup, content: .text(localBoardDup.preview))
        try await target.writer.write { db in
            try db.execute(
                sql: "UPDATE clip SET isArchived = 1, updatedAt = datetime('now', '-1 day')")
        }
        #expect(try await target.count() == 0)

        let summary = try await GanchoArchive.restore(from: dir, into: target)
        #expect(summary.inserted == 1)
        #expect(summary.skippedDuplicates == 2)
        #expect(summary.boardsCreated == 1)
        #expect(try await target.count() == 3)

        let promoted = try #require(try await target.item(id: localPinDup.id))
        #expect(promoted.isPinned)
        let needsUpload = try await target.writer.read { db in
            try Int.fetchOne(
                db, sql: "SELECT needsUpload FROM clip WHERE id = ?",
                arguments: [localPinDup.id.uuidString])
        }
        #expect(needsUpload == 1)
    }

    private func seedPlaceholderBoard(id: String, in store: GRDBClipboardStore) async throws {
        try await store.writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO pinboard
                        (id, name, sfSymbol, sortIndex, createdAt, isSystem, syncSystemFields, needsUpload)
                    VALUES (?, '', 'square.stack', 99, ?, 0, NULL, 0)
                    """,
                arguments: [id, now])
        }
    }

    private func seedNamedBoard(
        id: UUID, name: String, in store: GRDBClipboardStore
    ) async throws {
        try await store.writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO pinboard
                        (id, name, sfSymbol, sortIndex, createdAt, isSystem, syncSystemFields, needsUpload)
                    VALUES (?, ?, 'star', 1, ?, 0, NULL, 0)
                    """,
                arguments: [id.uuidString, name, now])
        }
    }

    @Test("Board identity reconciliation handles UUIDs, names, placeholders, and repeat restores")
    func boardReconciliationEdgeCases() async throws {
        let source = try makeStore()
        let sameIDBoard = try await source.createPinboard(name: "Archived Title")
        let nameMatchBoard = try await source.createPinboard(name: "design")
        let dupNameA = try await source.createPinboard(name: "Notes")
        let dupNameB = try await source.createPinboard(name: "Notes")
        let placeholderID = UUID().uuidString
        try await seedPlaceholderBoard(id: placeholderID, in: source)

        let clips = ["c1", "c2", "c3", "c4"].map { ClipItem(preview: $0, contentHash: "h-\($0)") }
        for clip in clips { try await source.insert(clip, content: .text(clip.preview)) }
        try await source.assign(clipID: clips[0].id, toBoard: sameIDBoard.id)
        try await source.assign(clipID: clips[1].id, toBoard: nameMatchBoard.id)
        try await source.assign(clipID: clips[2].id, toBoard: dupNameA.id)
        try await source.assign(clipID: clips[3].id, toBoard: dupNameB.id)
        try await source.writer.write { db in
            try db.execute(
                sql: "INSERT INTO clip_board (clipID, boardID) VALUES (?, ?)",
                arguments: [clips[0].id.uuidString, placeholderID])
        }

        let dir = tempArchiveDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let manifest = try await GanchoArchive.export(from: source, to: dir)
        #expect(manifest.boardCount == 5)
        #expect(manifest.membershipCount == 4)

        let target = try makeStore()
        try await seedNamedBoard(id: sameIDBoard.id, name: "Local Title", in: target)
        let localDesign = try await target.createPinboard(name: "Design")

        let first = try await GanchoArchive.restore(from: dir, into: target)
        #expect(first.inserted == 4)
        #expect(first.boardsCreated == 2)

        let boards = try await target.pinboards()
        #expect(boards.first { $0.id == sameIDBoard.id }?.name == "Local Title")
        #expect(try await target.boardIDs(forClip: clips[1].id) == [localDesign.id])
        #expect(boards.filter { $0.name == "Notes" }.count == 2)
        #expect(
            try await target.boardIDs(forClip: clips[2].id) != target.boardIDs(forClip: clips[3].id)
        )

        try await target.writer.write { db in
            try db.execute(
                sql: "UPDATE clip SET syncSystemFields = ?, needsUpload = 0",
                arguments: [Data([1])])
        }
        let second = try await GanchoArchive.restore(from: dir, into: target)
        #expect(second == GanchoArchive.RestoreSummary(inserted: 0, skippedDuplicates: 4))
        let dirtyCount = try await target.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM clip WHERE needsUpload = 1")
        }
        #expect(dirtyCount == 0)
    }

    @Test("Archive v2 integrity rejects corrupt boards, memberships, count mismatch, and bad v1")
    func integrityValidationRejectsTamperedV2AndInvalidV1() async throws {
        let source = try makeStore()
        _ = try await source.createPinboard(name: "Work")
        let clip = ClipItem(preview: "x", contentHash: "hx")
        try await source.insert(clip, content: .text("x"))

        let dir = tempArchiveDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await GanchoArchive.export(from: source, to: dir)

        // 1. Tampered boards.json -> checksumMismatch("boards.json")
        let boardsURL = dir.appendingPathComponent("boards.json")
        let originalBoards = try Data(contentsOf: boardsURL)
        try Data("[]".utf8).write(to: boardsURL)
        await #expect(throws: GanchoArchive.ArchiveError.checksumMismatch("boards.json")) {
            try await GanchoArchive.restore(from: dir, into: try makeStore())
        }
        try originalBoards.write(to: boardsURL)

        // 2. Tampered memberships.json -> checksumMismatch("memberships.json")
        let membershipsURL = dir.appendingPathComponent("memberships.json")
        let originalMemberships = try Data(contentsOf: membershipsURL)
        try Data("[{}]".utf8).write(to: membershipsURL)
        await #expect(throws: GanchoArchive.ArchiveError.checksumMismatch("memberships.json")) {
            try await GanchoArchive.restore(from: dir, into: try makeStore())
        }
        try originalMemberships.write(to: membershipsURL)

        // 3. Manifest boardCount mismatch -> corruptArchive
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let manifestURL = dir.appendingPathComponent("manifest.json")
        var manifest = try decoder.decode(
            GanchoArchive.Manifest.self, from: Data(contentsOf: manifestURL))
        manifest.boardCount = 99
        try encoder.encode(manifest).write(to: manifestURL)
        await #expect(throws: GanchoArchive.ArchiveError.self) {
            try await GanchoArchive.restore(from: dir, into: try makeStore())
        }

        // 4. v1 manifest declaring boardCount -> corruptArchive
        let badV1Dir = tempArchiveDir()
        defer { try? FileManager.default.removeItem(at: badV1Dir) }
        try writeV1Archive(rows: [makeRow(preview: "v1")], to: badV1Dir)
        let badV1ManifestURL = badV1Dir.appendingPathComponent("manifest.json")
        var badV1 = try decoder.decode(
            GanchoArchive.Manifest.self, from: Data(contentsOf: badV1ManifestURL))
        badV1.boardCount = 0
        try encoder.encode(badV1).write(to: badV1ManifestURL)
        await #expect(throws: GanchoArchive.ArchiveError.self) {
            try await GanchoArchive.restore(from: badV1Dir, into: try makeStore())
        }
    }
}

extension GanchoArchiveBoardRetentionTests {
    @Test("A deletion still queued for iCloud cannot remove what a restore brings back")
    func queuedDeletionsSpareRestoredRows() async throws {
        let source = try makeStore()
        // Two boards with one name: only their IDs can tell them apart.
        let board = try await source.createPinboard(name: "Notes")
        let twin = try await source.createPinboard(name: "Notes")
        let clip = ClipItem(preview: "revived", contentHash: "h-revived")
        try await source.insert(clip, content: .text("revived"))
        // Without a hash, only the ID identifies the clip.
        let hashless = ClipItem(preview: "hashless", contentHash: "")
        try await source.insert(hashless, content: .text("hashless"))
        for id in [clip.id, hashless.id] { try await source.assign(clipID: id, toBoard: board.id) }
        try await source.writer.write { db in
            try db.execute(sql: "UPDATE clip SET contentHash = '' WHERE preview = 'hashless'")
        }
        let dir = tempArchiveDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await GanchoArchive.export(from: source, to: dir)

        let target = try makeStore()
        let clipIDs = [clip.id.uuidString, hashless.id.uuidString].sorted()
        let boardIDs = [board.id.uuidString, twin.id.uuidString].sorted()
        try await target.writer.write { [now] db in
            for id in clipIDs {
                try db.execute(
                    sql: "INSERT INTO sync_tombstone (recordID, deletedAt) VALUES (?, ?)",
                    arguments: [id, now])
            }
            for id in boardIDs {
                try db.execute(
                    sql: "INSERT INTO board_tombstone (recordID, deletedAt) VALUES (?, ?)",
                    arguments: [id, now])
            }
        }

        let summary = try await GanchoArchive.restore(from: dir, into: target)
        #expect(summary.inserted == 2)
        #expect(summary.boardsCreated == 2)
        #expect(try await target.pendingDeletionRecordIDs().sorted() == clipIDs)
        #expect(try await target.pendingBoardDeletionRecordIDs().sorted() == boardIDs)

        // iCloud reports the deletions, then acknowledges them.
        _ = try await target.applyRemoteChanges(
            clips: [], boards: [], clipDeletions: clipIDs, boardDeletions: boardIDs)
        #expect(try await target.count() == 2)
        let notes = try await target.pinboards().filter { $0.name == "Notes" }
        #expect(notes.count == 2)
        var members: [Int] = []
        for note in notes { members.append(try await target.count(inBoard: note.id)) }
        #expect(members.sorted() == [0, 2])

        let pendingAgain = try await GanchoArchive.restore(from: dir, into: target)
        #expect(pendingAgain == .init(inserted: 0, skippedDuplicates: 2))
        for id in clipIDs { try await target.clearTombstone(recordID: id) }
        for id in boardIDs { try await target.clearBoardTombstone(recordID: id) }
        let settledAgain = try await GanchoArchive.restore(from: dir, into: target)
        #expect(settledAgain == .init(inserted: 0, skippedDuplicates: 2))
    }

    @Test(
        "Archived pins and boards reach a clip already here only when the archive is newer",
        arguments: [(-1.0, true), (0.4, false), (60, false)])
    func olderArchiveLeavesLocalCurationAlone(localOffset: Double, applies: Bool) async throws {
        let dir = tempArchiveDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try makeStore()
        let board = try await source.createPinboard(name: "Work")
        // The backup keeps whole seconds, so +0.4 s looks like the same instant.
        let row = makeRow(preview: "curated", isPinned: true)
        try await source.writer.write { db in
            try row.insert(db)
            try db.execute(
                sql: "INSERT INTO clip_board (clipID, boardID) VALUES (?, ?)",
                arguments: [row.id, board.id.uuidString])
        }
        try await GanchoArchive.export(from: source, to: dir)

        let target = try makeStore()
        var local = row
        local.isPinned = false
        local.updatedAt = row.updatedAt.addingTimeInterval(localOffset)
        let seeded = local
        try await target.writer.write { db in try seeded.insert(db) }
        try await seedNamedBoard(id: board.id, name: "Work", in: target)
        try await GanchoArchive.restore(from: dir, into: target)

        let id = try #require(UUID(uuidString: row.id))
        #expect(try await target.item(id: id)?.isPinned == applies)
        #expect(try await target.boardIDs(forClip: id) == (applies ? [board.id] : []))
    }

    @Test(
        "Clips already here that would expire are counted and take the protection",
        arguments: [GanchoArchive.RestoreProtection.putAtRiskInBoard(name: "Restored"), .pinAtRisk])
    func protectionReachesClipsAlreadyHere(
        _ protection: GanchoArchive.RestoreProtection
    ) async throws {
        let dir = tempArchiveDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeV1Archive(rows: [makeRow(preview: "old", age: 400 * 86_400)], to: dir)
        let target = try makeStore()
        let policy = RetentionPolicy(global: .year)
        // First without protection, by mistake.
        try await GanchoArchive.restore(from: dir, into: target)

        let inspection = try await GanchoArchive.inspectRestore(
            from: dir, into: target, policy: policy, now: now)
        #expect(inspection.newClips == 0)
        #expect(inspection.atRiskProtectable == 1)
        let summary = try await GanchoArchive.restore(
            from: dir, into: target, protection: protection, policy: policy, now: now)
        #expect(summary.inserted == 0)

        let purge = try await RetentionEngine(store: target).runPurge(policy: policy, now: now)
        #expect(purge.totalRowsPurged == 0)
        let after = try await GanchoArchive.inspectRestore(
            from: dir, into: target, policy: policy, now: now)
        #expect(after.atRiskProtectable == 0)
    }

    @Test("Keep history forever is offered only when the clips would stay in view")
    func keepForeverOffer() async throws {
        let dir = tempArchiveDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = try makeStore()
        func offers(
            ageInDays: Double, window: RetentionPolicy.Window, tier: UserTier,
            syncEnabled: Bool = false, extra: [ClipRow] = []
        ) async throws
            -> Bool
        {
            try? FileManager.default.removeItem(at: dir)
            try writeV1Archive(
                rows: [makeRow(preview: "old", age: ageInDays * 86_400)] + extra, to: dir)
            return try await GanchoArchive.inspectRestore(
                from: dir, into: target, policy: RetentionPolicy(global: window), now: now
            ).offersKeepForever(tier: tier, syncEnabled: syncEnabled)
        }
        #expect(try await offers(ageInDays: 400, window: .year, tier: .pro))
        #expect(try await !offers(ageInDays: 400, window: .year, tier: .free))
        // An iPhone keeps its own one-year limit and syncs what it deletes.
        #expect(
            try await !offers(ageInDays: 400, window: .year, tier: .pro, syncEnabled: true))
        #expect(try await offers(ageInDays: 60, window: .month, tier: .free))
        #expect(try await !offers(ageInDays: 60, window: .never, tier: .pro))

        // A full Free history leaves no room for the restored clip.
        let seed = makeRow(preview: "seed")
        try await target.writer.write { db in
            for index in 0..<FreeTierLimits.historyItems {
                var row = seed
                row.id = UUID().uuidString
                row.contentHash = "seed-\(index)"
                try row.insert(db)
            }
        }
        #expect(try await !offers(ageInDays: 60, window: .month, tier: .free))

        // A JWT with time left takes no room on Free, here or in the archive.
        try await target.writer.write { db in
            try db.execute(
                sql: "UPDATE clip SET kind = 'jwt', expiresAt = ? WHERE contentHash = 'seed-0'",
                arguments: [now.addingTimeInterval(600)])
        }
        var token = makeRow(preview: "token")
        token.kind = ClipContentKind.jwt.rawValue
        token.expiresAt = now.addingTimeInterval(600)
        #expect(
            try await offers(ageInDays: 60, window: .month, tier: .free, extra: [token]))
    }

    @Test("A deleted board comes back with its clips; one still here keeps the local choice")
    func recreatedBoardsRegainTheirClips() async throws {
        let dir = tempArchiveDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try makeStore()
        let deleted = try await store.createPinboard(name: "Deleted")
        let kept = try await store.createPinboard(name: "Kept")
        let row = makeRow(preview: "old", age: 400 * 86_400)
        try await store.writer.write { db in try row.insert(db) }
        let clipID = try #require(UUID(uuidString: row.id))
        for board in [deleted, kept] { try await store.assign(clipID: clipID, toBoard: board.id) }
        try await GanchoArchive.export(from: store, to: dir)
        try await store.deletePinboardForSync(id: deleted.id)
        try await store.unassign(clipID: clipID, fromBoard: kept.id)

        let policy = RetentionPolicy(global: .year)
        let inspection = try await GanchoArchive.inspectRestore(
            from: dir, into: store, policy: policy, now: now)
        #expect(inspection.atRiskProtectable == 0)
        #expect(try await GanchoArchive.restore(from: dir, into: store).boardsCreated == 1)

        let restored = try #require(try await store.pinboards().first { $0.name == "Deleted" })
        #expect(try await store.boardIDs(forClip: clipID) == [restored.id])

        // Once it is back, taking the clip off again is respected.
        try await store.unassign(clipID: clipID, fromBoard: restored.id)
        try await GanchoArchive.restore(from: dir, into: store)
        #expect(try await store.boardIDs(forClip: clipID).isEmpty)
    }

    @Test(
        "A stale iCloud copy cannot undo the protection chosen on restore",
        arguments: [GanchoArchive.RestoreProtection.putAtRiskInBoard(name: "Restored"), .pinAtRisk])
    func staleRemoteCopyKeepsProtection(_ protection: GanchoArchive.RestoreProtection) async throws
    {
        let dir = tempArchiveDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let row = makeRow(preview: "old", age: 400 * 86_400)
        try writeV1Archive(rows: [row], to: dir)
        let target = try makeStore()
        let policy = RetentionPolicy(global: .year)
        try await GanchoArchive.restore(
            from: dir, into: target, protection: protection, policy: policy, now: now)

        try await applyStaleCopy(of: row, to: target)

        let purge = try await RetentionEngine(store: target).runPurge(policy: policy, now: now)
        #expect(purge.totalRowsPurged == 0)
    }

    @Test("A stale iCloud copy cannot undo a restored board membership")
    func staleRemoteCopyKeepsMembership() async throws {
        let dir = tempArchiveDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try makeStore()
        let row = makeRow(preview: "old", age: 400 * 86_400)
        let board = try await source.createPinboard(name: "Work")
        try await source.writer.write { db in
            try row.insert(db)
            try db.execute(
                sql: "INSERT INTO clip_board (clipID, boardID) VALUES (?, ?)",
                arguments: [row.id, board.id.uuidString])
        }
        try await GanchoArchive.export(from: source, to: dir)
        let target = try makeStore()
        try await GanchoArchive.restore(from: dir, into: target)

        try await applyStaleCopy(of: row, to: target)

        let clipID = try #require(UUID(uuidString: row.id))
        #expect(try await target.boardIDs(forClip: clipID) == [board.id])
    }

    private func applyStaleCopy(of row: ClipRow, to store: GRDBClipboardStore) async throws {
        _ = try await store.applyRemoteChanges(
            clips: [
                RemoteClipChange(
                    item: row.item, content: .text(row.preview), systemFields: Data([1]),
                    boardIDs: [])
            ],
            boards: [], clipDeletions: [], boardDeletions: [])
    }

    @Test("Restoring a secret keeps the pending deletion of its iCloud copy")
    func restoredSecretKeepsTombstone() async throws {
        let dir = tempArchiveDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let row = makeRow(preview: "secret", isSensitive: true)
        try writeV1Archive(rows: [row], to: dir)
        let target = try makeStore()
        try await target.writer.write { [now] db in
            try db.execute(
                sql: "INSERT INTO sync_tombstone (recordID, deletedAt) VALUES (?, ?)",
                arguments: [row.id, now])
        }
        #expect(try await GanchoArchive.restore(from: dir, into: target).inserted == 1)
        #expect(try await target.pendingDeletionRecordIDs() == [row.id])
    }

    @Test("Archived boards that share a name never merge into one local board")
    func sameNameBoardsStaySeparate() async throws {
        let dir = tempArchiveDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try makeStore()
        let kept = try await source.createPinboard(name: "Notes")
        let deleted = try await source.createPinboard(name: "Notes")
        try await GanchoArchive.export(from: source, to: dir)

        // One of the two is still there.
        let sameLibrary = try makeStore()
        try await seedNamedBoard(id: kept.id, name: "Notes", in: sameLibrary)
        #expect(try await GanchoArchive.restore(from: dir, into: sameLibrary).boardsCreated == 1)
        #expect(try await sameLibrary.pinboards().contains { $0.id == deleted.id })

        // An unrelated board has the same name.
        let otherLibrary = try makeStore()
        _ = try await otherLibrary.createPinboard(name: "Notes")
        #expect(try await GanchoArchive.restore(from: dir, into: otherLibrary).boardsCreated == 2)

        // The remaining board was renamed to the deleted board's name.
        let renamedDir = tempArchiveDir()
        defer { try? FileManager.default.removeItem(at: renamedDir) }
        let renamedSource = try makeStore()
        let work = try await renamedSource.createPinboard(name: "Work")
        _ = try await renamedSource.createPinboard(name: "Notes")
        try await GanchoArchive.export(from: renamedSource, to: renamedDir)
        let renamedLibrary = try makeStore()
        try await seedNamedBoard(id: work.id, name: "Notes", in: renamedLibrary)
        #expect(
            try await GanchoArchive.restore(from: renamedDir, into: renamedLibrary).boardsCreated
                == 1)
    }

    @Test("A blank-named board the person made survives, and a sync stub takes the archived name")
    func blankBoardsAndStubs() async throws {
        let dir = tempArchiveDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try makeStore()
        let blankID = UUID()
        try await seedNamedBoard(id: blankID, name: "  ", in: source)
        let work = try await source.createPinboard(name: "Work", sfSymbol: "briefcase")
        try await GanchoArchive.export(from: source, to: dir)

        let target = try makeStore()
        try await seedPlaceholderBoard(id: work.id.uuidString, in: target)
        try await GanchoArchive.restore(from: dir, into: target)

        let boards = try await target.pinboards()
        #expect(boards.contains { $0.id == blankID })
        let adopted = try #require(boards.first { $0.id == work.id })
        #expect(adopted.name == "Work")
        #expect(adopted.sfSymbol == "briefcase")
    }

    @Test("A row whose blob the archive lacks still takes the blob lease")
    func undeclaredBlobTakesTheLease() async throws {
        let dir = tempArchiveDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var row = makeRow(preview: "image", kind: .image)
        row.contentText = nil
        row.contentBlobHash = String(repeating: "a", count: 64)
        try writeV1Archive(rows: [row], to: dir)
        let target = try makeStore()
        let held = try await target.acquireBlobOwnership()
        defer { held.release() }
        await #expect(throws: StoreProcessOwnership.Failure.self) {
            try await GanchoArchive.restore(from: dir, into: target)
        }
    }
}
