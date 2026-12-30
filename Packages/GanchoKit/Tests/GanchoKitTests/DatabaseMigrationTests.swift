import Foundation
import GRDB
import Testing

@_spi(GanchoInternal) @testable import GanchoKit

@Suite("Canonical database migrations")
struct DatabaseMigrationTests {
    private static let legacyStartingPoints = [
        GanchoDatabaseMigrator.Identifier.clips.rawValue,
        GanchoDatabaseMigrator.Identifier.sync.rawValue,
        GanchoDatabaseMigrator.Identifier.hotQueryIndexes.rawValue
    ]

    @Test("Migration identifiers remain byte-for-byte compatible and ordered")
    func canonicalIdentifiers() {
        #expect(
            GanchoDatabaseMigrator.identifiers == [
                "v1-clips",
                "v2-fts",
                "v3-purge-log",
                "v4-pinboards",
                "v5-archive",
                "v6-snippets",
                "v7-embeddings",
                "v8-sync",
                "v9-mcp-access-log",
                "v10-boards",
                "v11-favorites",
                "v12-board-sync",
                "v13-snippet-keyword",
                "v14-board-tombstone",
                "v15-reupload-board-members",
                "v16-hot-query-indexes",
                "v17-frecency-boards-insights",
                "v18-fts-prefix-indexes",
                "v19-mcp-client-ledger",
                "v20-private-activity-receipt",
                "v21-discovery-indexes",
                "v22-saved-filters",
                "v23-inbox-receipts",
                "v24-inbox-receipt-clip", "v25-text-recipes",
                "v26-embedding-cleanup",
                "v27-image-size",
                "v28-local-secrets",
                "v29-paste-events",
                "v30-clip-parts",
                "v31-mcp-access-context",
                "v32-snippet-suggestions",
                "v33-last-pasted",
                "v34-quick-paste-indexes",
                "v35-snippet-literal",
                "v36-restored-membership",
                "v37-local-masked-kinds",
                "v38-fts-secure-delete"
            ])
        #expect(Set(GanchoDatabaseMigrator.identifiers).count == 38)
    }

    @Test(
        "v1, v8, and v16 stores preserve rows while upgrading to current",
        arguments: legacyStartingPoints)
    func legacyStoresUpgrade(_ startingPoint: String) async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try store.migrate(upTo: startingPoint)
        let clipID = try #require(UUID(uuidString: "11111111-2222-4333-8444-555555555555"))
        try await store.writer.write { db in
            try Self.insertLegacyClip(id: clipID, marker: startingPoint, in: db)
        }

        try store.migrate()

        let item = try #require(try await store.items().first { $0.id == clipID })
        #expect(item.preview == "legacy \(startingPoint)")
        #expect(try await store.content(for: clipID) == .text("body \(startingPoint)"))
        #expect(try await appliedMigrations(in: store) == GanchoDatabaseMigrator.identifiers)
        let receiptColumns = try await store.writer.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info('clip_app_stats')")
        }
        #expect(receiptColumns.contains("sensitiveItemsExpired"))
        let clipColumns = try await store.writer.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info('clip')")
        }
        #expect(clipColumns.contains("imageWidth") && clipColumns.contains("imageHeight"))
        #expect(clipColumns.contains("isLiteralText"))
        #expect(item.imageInfo == nil)
        #expect(!item.isLiteralText)
    }

    @Test("v28 takes uploaded secrets out of iCloud and keeps them on the device")
    func localSecretsMigration() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try store.migrate(upTo: GanchoDatabaseMigrator.Identifier.imageSize.rawValue)
        let secret = UUID()
        let unackedSecret = UUID()
        let localSecret = UUID()
        let plain = UUID()
        try await store.writer.write { db in
            for (id, sensitive, fields, dirty) in [
                (secret, 1, Data([1]) as Data?, 0), (unackedSecret, 1, nil, 1),
                (localSecret, 1, nil, 0), (plain, 0, Data([2]), 1)
            ] {
                try Self.insertLegacyClip(id: id, marker: id.uuidString, in: db)
                try db.execute(
                    sql: "UPDATE clip SET isSensitive = ?, syncSystemFields = ?, needsUpload = ? "
                        + "WHERE id = ?",
                    arguments: [sensitive, fields, dirty, id.uuidString])
            }
        }

        try store.migrate()

        #expect(
            Set(try await store.pendingDeletionRecordIDs())
                == [secret.uuidString, unackedSecret.uuidString])
        #expect(try await store.systemFields(for: secret) == nil)
        #expect(try await store.content(for: secret) == .text("body \(secret.uuidString)"))
        #expect(try await store.systemFields(for: plain) == Data([2]))
        #expect(try await store.pendingUploadIDs() == [plain])
    }

    @Test("v33 adds an empty paste time, leaves last use alone, and indexes the paste order")
    func lastPastedMigration() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try store.migrate(upTo: GanchoDatabaseMigrator.Identifier.snippetSuggestions.rawValue)
        let clipID = UUID()
        let usedAt = Date(timeIntervalSince1970: 1_800_000_500)
        try await store.writer.write { db in
            try Self.insertLegacyClip(id: clipID, marker: "v32", in: db)
            try db.execute(
                sql: "UPDATE clip SET lastUsedAt = ? WHERE id = ?",
                arguments: [usedAt, clipID.uuidString])
        }

        try store.migrate()

        let item = try #require(try await store.item(id: clipID))
        #expect(item.lastUsedAt == usedAt)
        #expect(item.lastPastedAt == nil, "drags and other devices' uses are not pastes")
        let indexSQL = try await store.writer.read { db in
            try String.fetchOne(
                db, sql: "SELECT sql FROM sqlite_master WHERE name = 'idx_clip_recent_paste'")
        }
        #expect(indexSQL?.contains("WHERE isArchived = 0") == true)
    }

    /// A store carrying enough rows AND statistics for the planner to make a
    /// realistic choice. Both tables matter: an empty `clip_embedding` makes
    /// SQLite take any index that exists, which is how the first version of
    /// this test passed while proving nothing.
    private func makeAnalyzedStore() async throws -> GRDBClipboardStore {
        let store = GRDBClipboardStore(
            writer: try DatabaseQueue(),
            blobs: BlobStore(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("plan-\(UUID().uuidString)")))
        try store.migrate()
        let seeded = (0..<2_000).map { index in
            (
                item: ClipItem(
                    kind: .text, title: "t\(index)", preview: "p\(index)",
                    contentHash: "h\(index)",
                    sourceAppBundleID: "com.app.\(index % 12)"),
                content: ClipContent.text("body")
            )
        }
        try await store.importBatch(seeded)
        try await store.writer.write { db in
            // Written at the version `saveEmbedding` actually writes: the stale
            // predicate is `< currentVersion`, so its selectivity is the point.
            for entry in seeded {
                try db.execute(
                    sql: """
                        INSERT INTO clip_embedding (clipID, dimension, vector, modelVersion)
                        VALUES (?, ?, ?, ?)
                        """,
                    arguments: [
                        entry.item.id.uuidString, 4, Data(count: 16),
                        EmbeddingModelInfo.currentVersion
                    ])
            }
            try db.execute(sql: "ANALYZE")
        }
        return store
    }

    @Test("Both halves of the paste recents walk an index without a sort")
    func pasteRecentsUseIndexes() async throws {
        let store = try await makeAnalyzedStore()
        try await store.writer.write { db in
            // Some pins and pastes, so the statistics see both populations.
            try db.execute(sql: "UPDATE clip SET isPinned = 1 WHERE rowid % 50 = 0")
            try db.execute(
                sql: "UPDATE clip SET lastPastedAt = createdAt WHERE rowid % 7 = 0")
            try db.execute(sql: "ANALYZE")
        }
        let plans = try await store.writer.read { db in
            try [
                GRDBClipboardStore.pinnedByCapture(now: .now),
                GRDBClipboardStore.unpinnedByPaste(now: .now)
            ].map { request in
                let statement = try request.limit(100).makePreparedRequest(db).statement
                return try Row.fetchAll(
                    db, sql: "EXPLAIN QUERY PLAN " + statement.sql,
                    arguments: statement.arguments
                ).map { $0["detail"] as String }.joined(separator: " | ")
            }
        }
        #expect(plans[0].contains("idx_clip_browse"), "\(plans[0])")
        #expect(plans[1].contains("idx_clip_recent_paste"), "\(plans[1])")
        #expect(plans.allSatisfy { !$0.contains("TEMP B-TREE") }, "\(plans)")
    }

    @Test("Both Quick Paste recents queries walk an index without a sort")
    func quickPasteRecentsUseIndexes() async throws {
        let store = try await makeAnalyzedStore()
        try await store.writer.write { db in
            try db.execute(sql: "UPDATE clip SET isPinned = 1 WHERE rowid % 50 = 0")
            try db.execute(
                sql: "UPDATE clip SET lastPastedAt = createdAt WHERE rowid % 7 = 0")
            try db.execute(sql: "ANALYZE")
        }
        let plans = try await store.writer.read { db in
            try [
                GRDBClipboardStore.quickPasteByCapture(now: .now),
                GRDBClipboardStore.quickPasteByPaste(now: .now)
            ].map { request in
                let statement = try request.limit(9).makePreparedRequest(db).statement
                return try Row.fetchAll(
                    db, sql: "EXPLAIN QUERY PLAN " + statement.sql,
                    arguments: statement.arguments
                ).map { $0["detail"] as String }.joined(separator: " | ")
            }
        }
        #expect(plans[0].contains("clip_on_createdAt"), "\(plans[0])")
        #expect(plans[1].contains("idx_clip_quick_paste_paste"), "\(plans[1])")
        #expect(plans.allSatisfy { !$0.contains("TEMP B-TREE") }, "\(plans)")
    }

    @Test("The v21 source-app index covers discovery, and keeps covering it")
    func sourceAppIndexCoversDiscovery() async throws {
        // An index the planner declines is not free — it is write cost on every
        // insert and update, paid forever, for nothing. So assert the plan, not
        // the index's existence. Two other candidates were dropped for exactly
        // that reason: the sync-pending OR predicate the planner would not use,
        // and the board EXISTS an existing index already served.
        let store = try await makeAnalyzedStore()
        let plan = try await store.writer.read { db in
            try String.fetchAll(
                db,
                sql: """
                    EXPLAIN QUERY PLAN
                    SELECT sourceAppBundleID AS bundleID, COUNT(*) AS clipCount,
                           MAX(createdAt) AS mostRecentCapture
                    FROM clip
                    WHERE isArchived = 0
                      AND sourceAppBundleID IS NOT NULL
                      AND TRIM(sourceAppBundleID) <> ''
                    GROUP BY sourceAppBundleID
                    ORDER BY mostRecentCapture DESC, bundleID ASC
                    LIMIT ?
                    """, arguments: [8], adapter: ColumnMapping(["detail": "detail"]))
        }

        // COVERING specifically. Narrowing the partial index to also require
        // `TRIM(sourceAppBundleID) <> ''` — which looks like a tidy-up, since
        // the query has that term — still uses the index but stops covering it,
        // so every group pays a table fetch. This assertion is what keeps that
        // from landing as a cleanup.
        #expect(
            plan.contains { $0.contains("COVERING INDEX idx_clip_source_app") },
            "source-app discovery fell back to: \(plan)")
        #expect(
            !plan.contains { $0.contains("TEMP B-TREE FOR GROUP BY") },
            "the group-by sort came back: \(plan)")
    }

    @Test("The v21 embedding index serves the real stale-vector query")
    func embeddingIndexServesTheStaleLookup() async throws {
        // Verbatim `staleEmbeddingClipIDs`, join and predicates included: the
        // join order decides whether this index is reachable at all. Driven
        // from `clip` instead, SQLite reaches the embeddings through the
        // primary-key autoindex and never touches `idx_clip_embedding_model`.
        //
        // The first version of this test asked
        // `SELECT clipID FROM clip_embedding WHERE modelVersion < 99` against
        // an empty table and passed for two unrelated wrong reasons: with no
        // rows the planner takes any index, and `< 99` matches every row, which
        // on real data makes it prefer a scan.
        let store = try await makeAnalyzedStore()
        let excludedKinds = GRDBClipboardStore.embeddingIneligibleKinds
        let placeholders = excludedKinds.map { _ in "?" }.joined(separator: ", ")
        let plan = try await store.writer.read { db in
            var arguments: [any DatabaseValueConvertible] = [EmbeddingModelInfo.currentVersion]
            arguments.append(contentsOf: excludedKinds)
            arguments.append(16)
            return try String.fetchAll(
                db,
                sql: """
                    EXPLAIN QUERY PLAN
                    SELECT e.clipID FROM clip_embedding e
                    JOIN clip c ON c.id = e.clipID
                    WHERE e.modelVersion < ? AND c.isArchived = 0 AND c.isSensitive = 0
                      AND c.kind NOT IN (\(placeholders))
                    LIMIT ?
                    """,
                arguments: StatementArguments(arguments),
                adapter: ColumnMapping(["detail": "detail"]))
        }

        #expect(
            plan.contains { $0.contains("idx_clip_embedding_model") },
            "stale-embedding lookup fell back to: \(plan)")
    }

    @Test("A failed migration rolls back its DDL and the canonical migrator resumes")
    func interruptedMigrationResumes() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try store.migrate(upTo: GanchoDatabaseMigrator.Identifier.mcpAccessLog.rawValue)
        try await store.writer.write { db in
            try db.create(table: "clip_board") { table in
                table.column("conflict", .text)
            }
        }

        #expect(throws: (any Error).self) {
            try store.migrate(upTo: GanchoDatabaseMigrator.Identifier.boards.rawValue)
        }

        let interruptedState = try await store.writer.read { db in
            let boardColumns = try String.fetchAll(
                db, sql: "SELECT name FROM pragma_table_info('pinboard')")
            let applied = try GanchoDatabaseMigrator.make().appliedMigrations(db)
            return (boardColumns, applied)
        }
        #expect(!interruptedState.0.contains("sfSymbol"))
        #expect(
            interruptedState.1
                == Array(
                    GanchoDatabaseMigrator.identifiers.prefix(
                        through: GanchoDatabaseMigrator.Identifier.mcpAccessLog.rawValue)))

        try await store.writer.write { db in
            try db.drop(table: "clip_board")
        }
        try store.migrate()

        #expect(try await appliedMigrations(in: store) == GanchoDatabaseMigrator.identifiers)
        let recoveredColumns = try await store.writer.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info('clip_board')")
        }
        #expect(Set(recoveredColumns).isSuperset(of: ["clipID", "boardID"]))
    }

    #if SQLITE_HAS_CODEC
        @Test(
            "Encrypted v1, v8, and v16 fixtures upgrade with their content intact",
            arguments: legacyStartingPoints)
        func encryptedLegacyStoresUpgrade(_ startingPoint: String) async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
                "encrypted-migration-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            let databaseURL = directory.appendingPathComponent("gancho.sqlite")
            let passphrase = String(repeating: "0123456789abcdef", count: 4)
            let clipID = try #require(
                UUID(uuidString: "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE"))

            var configuration = Configuration()
            configuration.prepareDatabase { db in
                try db.usePassphrase(passphrase)
            }
            do {
                let queue = try DatabaseQueue(path: databaseURL.path, configuration: configuration)
                try GanchoDatabaseMigrator.make().migrate(queue, upTo: startingPoint)
                try await queue.write { db in
                    try Self.insertLegacyClip(id: clipID, marker: startingPoint, in: db)
                }
            }

            let store = try GRDBClipboardStore(directory: directory, passphrase: passphrase)

            #expect(try await store.content(for: clipID) == .text("body \(startingPoint)"))
            #expect(try await appliedMigrations(in: store) == GanchoDatabaseMigrator.identifiers)
            let header = try Data(contentsOf: databaseURL).prefix(16)
            #expect(header != Data("SQLite format 3\u{0}".utf8))
        }

        /// The weekly upgrade-launch benchmark seeds 100k rows this way; a small
        /// seed here breaks the pull request that adds a clip column instead.
        @Test("An encrypted store seeded before the prefix index upgrades on open")
        func encryptedPrePrefixSeedUpgrades() async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
                "encrypted-seed-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let passphrase = String(repeating: "0123456789abcdef", count: 4)

            let seeded = try await LegacySchemaSeed.seedEncryptedStore(
                at: directory, passphrase: passphrase,
                upTo: GanchoDatabaseMigrator.Identifier.frecencyBoardsInsights.rawValue,
                fixtures: ClipFixtures.make(count: 50))
            #expect(seeded?.contains("prefix") == false)

            let store = try GRDBClipboardStore(directory: directory, passphrase: passphrase)
            #expect(try await !store.search(ClipSearchQuery(text: "deploy")).isEmpty)
            #expect(
                try await LegacySchemaSeed.ftsDefinition(in: store.writer)?.contains("prefix")
                    == true)
        }
    #endif

    private func makeStore() throws -> (GRDBClipboardStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "migration-fixture-\(UUID().uuidString)", isDirectory: true)
        let store = GRDBClipboardStore(
            writer: try DatabaseQueue(), blobs: BlobStore(directory: directory))
        return (store, directory)
    }

    private func appliedMigrations(in store: GRDBClipboardStore) async throws -> [String] {
        try await store.writer.read { db in
            try GanchoDatabaseMigrator.make().appliedMigrations(db)
        }
    }

    private static func insertLegacyClip(id: UUID, marker: String, in db: Database) throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        try db.execute(
            sql: """
                INSERT INTO clip (
                    id, createdAt, updatedAt, kind, title, preview, contentHash,
                    isPinned, isSensitive, tags, contentText
                ) VALUES (?, ?, ?, 'text', '', ?, ?, 0, 0, '[]', ?)
                """,
            arguments: [
                id.uuidString, date, date, "legacy \(marker)", "hash-\(marker)",
                "body \(marker)"
            ])
    }
}

extension DatabaseMigrationTests {
    @Test("v35 adds isLiteralText defaulting to 0 and backfills escape-only snippets")
    func snippetLiteralMigration() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try store.migrate(upTo: GanchoDatabaseMigrator.Identifier.quickPasteIndexes.rawValue)

        let sedSnippet = UUID()
        let mixedSnippet = UUID()
        let plainSnippet = UUID()
        let cssSnippet = UUID()
        let escapedClip = UUID()
        try await store.writer.write { db in
            for (id, body, isSnippet) in [
                (sedSnippet, #"a\{2,3\}"#, 1),
                (mixedSnippet, #"C:\Users\{name}"#, 1),
                (plainSnippet, "Hello {name}", 1),
                (cssSnippet, #"a { color: red } \{x\}"#, 1),
                (escapedClip, #"a\{2,3\}"#, 0)
            ] {
                try Self.insertLegacyClip(id: id, marker: id.uuidString, in: db)
                try db.execute(
                    sql: """
                        UPDATE clip
                        SET contentText = ?, isSnippet = ?, syncSystemFields = ?, needsUpload = 0
                        WHERE id = ?
                        """,
                    arguments: [body, isSnippet, Data([1]), id.uuidString])
            }
        }

        try store.migrate()

        #expect(try await store.item(id: sedSnippet)?.isLiteralText == true)
        #expect(try await store.item(id: cssSnippet)?.isLiteralText == true)
        #expect(try await store.item(id: mixedSnippet)?.isLiteralText == false)
        #expect(try await store.item(id: plainSnippet)?.isLiteralText == false)
        #expect(try await store.item(id: escapedClip)?.isLiteralText == false)
        #expect(try await store.pendingUploadIDs().isEmpty)
    }
}

extension Array where Element: Equatable {
    fileprivate func prefix(through element: Element) -> ArraySlice<Element> {
        guard let index = firstIndex(of: element) else { return [] }
        return self[...index]
    }
}
