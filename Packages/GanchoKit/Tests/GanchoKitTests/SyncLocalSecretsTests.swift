import Foundation
import GRDB
import Testing

@_spi(GanchoInternal) @testable import GanchoKit

@Suite("Secrets stay local — sync never touches a sensitive clip")
struct SyncLocalSecretsTests {
    private func makeStore() throws -> GRDBClipboardStore {
        let store = GRDBClipboardStore(
            writer: try DatabaseQueue(),
            blobs: BlobStore(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("secrets-\(UUID().uuidString)")))
        try store.migrate()
        return store
    }

    @Test("A secret never uploads, even after a sync reset or an edit")
    func secretNeverUploads() async throws {
        let store = try makeStore()
        let secret = ClipItem(
            kind: .secret, preview: "●●●● 4Q2v", contentHash: "s", isSensitive: true)
        try await store.insert(secret, content: .text("AKIAIOSFODNN7EXAMPLE"))
        try await store.markNeedsUpload(id: secret.id)
        try await store.forgetAllSyncFields()

        #expect(try await store.pendingUploads().isEmpty)
        #expect(try await store.pendingUploadCount() == 0)
        #expect(try await store.pendingUploadIDs().isEmpty)
        #expect(try await store.pendingUpload(id: secret.id) == nil)
        #expect(try await store.uploadState(id: secret.id) == nil)
    }

    @Test("A remote secret never lands, and a remote change never touches a local secret")
    func remoteNeverTouchesSecrets() async throws {
        let store = try makeStore()
        let base = Date(timeIntervalSince1970: 1_000_000)
        let remoteSecret = ClipItem(
            updatedAt: base, kind: .secret, preview: "●●●● 4Q2v", contentHash: "r",
            isSensitive: true)
        #expect(
            try await store.applyRemoteUpsert(
                remoteSecret, content: .text("remote key"), systemFields: Data([1])) == false)
        #expect(try await store.items().isEmpty)

        let local = ClipItem(
            updatedAt: base, kind: .secret, preview: "●●●● 9Zx1", contentHash: "l",
            isSensitive: true)
        try await store.insert(local, content: .text("local key"))
        let newer = ClipItem(
            id: local.id, updatedAt: base.addingTimeInterval(60), preview: "plain",
            contentHash: "p")
        #expect(
            try await store.applyRemoteUpsert(
                newer, content: .text("plain"), systemFields: Data([2])) == false)
        #expect(try await store.content(for: local.id) == .text("local key"))
        #expect(try await store.systemFields(for: local.id) == nil)

        try await store.applyRemoteDeletion(recordID: local.id.uuidString)
        let summary = try await store.applyRemoteChanges(
            clips: [], boards: [], clipDeletions: [local.id.uuidString], boardDeletions: [])
        #expect(summary.failed == 0)
        #expect(try await store.content(for: local.id) == .text("local key"))
    }

    @Test("A remote secret writes no blob and is queued to leave iCloud")
    func remoteSecretLeavesNoBlobAndIsRetracted() async throws {
        let blobs = FileManager.default.temporaryDirectory
            .appendingPathComponent("secrets-blobs-\(UUID().uuidString)")
        let store = GRDBClipboardStore(
            writer: try DatabaseQueue(), blobs: BlobStore(directory: blobs))
        try store.migrate()
        defer { try? FileManager.default.removeItem(at: blobs) }
        let plain = ClipItem(preview: "kept", contentHash: "k")
        try await store.insert(plain, content: .text("kept"))
        let image = ClipItem(kind: .image, contentHash: "i", isSensitive: true)
        let text = ClipItem(kind: .secret, contentHash: "t", isSensitive: true)
        let collidingWithPlain = ClipItem(
            id: plain.id, updatedAt: .now.addingTimeInterval(60), kind: .secret,
            contentHash: "c", isSensitive: true)

        let summary = try await store.applyRemoteChanges(
            clips: [
                RemoteClipChange(
                    item: image,
                    content: .binary(
                        data: Data(repeating: 7, count: 64),
                        typeIdentifier: "public.png"), systemFields: Data([1]), boardIDs: []),
                RemoteClipChange(
                    item: collidingWithPlain, content: .text("key"), systemFields: Data([3]),
                    boardIDs: [])
            ], boards: [], clipDeletions: [], boardDeletions: [])
        _ = try await store.applyRemoteUpsert(text, content: .text("key"), systemFields: Data([2]))

        #expect(summary.skippedAsStale == 2 && summary.failed == 0)
        #expect(try await store.items().map(\.id) == [plain.id])
        #expect(try await store.content(for: plain.id) == .text("kept"))
        let tombstones = Set(try await store.pendingDeletionRecordIDs())
        #expect(tombstones == [image.id.uuidString, text.id.uuidString])
        let files = FileManager.default.enumerator(
            at: blobs, includingPropertiesForKeys: [.isRegularFileKey],
            options: .skipsHiddenFiles)?.compactMap { $0 as? URL }
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
        #expect(files?.isEmpty ?? true, "no secret bytes reach the blob store")
    }

    @Test("In-flight upload acks and sync resets never stamp sync metadata onto a secret row")
    func syncMutationsNeverStampSecretRows() async throws {
        let store = try makeStore()
        let t1 = Date(timeIntervalSince1970: 1_750_000_000)
        let t2 = t1.addingTimeInterval(5)

        let secret = ClipItem(
            createdAt: t1, updatedAt: t1, kind: .secret, preview: "●●●●",
            contentHash: "s", isSensitive: true)
        try await store.insert(secret, content: .text("local-secret-fixture"))

        func needsUpload() async throws -> Int? {
            try await store.writer.read { db in
                try Int.fetchOne(
                    db, sql: "SELECT needsUpload FROM clip WHERE id = ?",
                    arguments: [secret.id.uuidString])
            }
        }

        // Each mutation is checked on its own: the reset clears system fields
        // for every row, so asserting only at the end would hide a stamped ack.
        try await store.markUploaded(id: secret.id, systemFields: Data([9, 9]), uploadedAt: t2)
        #expect(try await store.systemFields(for: secret.id) == nil)
        #expect(try await store.syncedCount() == 0)
        #expect(try await store.pendingDeletionRecordIDs() == [secret.id.uuidString])
        try await store.markNeedsUpload(id: secret.id)
        #expect(try await needsUpload() != 1)
        try await store.forgetAllSyncFields()
        #expect(try await needsUpload() != 1)
        #expect(try await store.pendingUploads().isEmpty)
    }

    @Test("SQL protection predicates match ClipSafePresentation.requiresMasking for every kind")
    func sqlAndSwiftProtectionParity() async throws {
        let store = try makeStore()
        var expectedProtected: [UUID: Bool] = [:]
        for kind in ClipContentKind.allCases {
            for isSensitive in [false, true] {
                let item = ClipItem(
                    kind: kind, preview: "synthetic",
                    contentHash: "\(kind.rawValue)-\(isSensitive)", isSensitive: isSensitive)
                try await store.insert(item, content: .text("synthetic"))
                expectedProtected[item.id] = ClipSafePresentation.requiresMasking(item)
            }
        }

        let (protectedIDs, unprotectedIDs) = try await store.writer.read {
            db -> (Set<UUID>, Set<UUID>) in
            let protected = Set(
                try String.fetchAll(
                    db, sql: "SELECT id FROM clip WHERE \(ClipSafePresentation.isProtectedSQL())"
                ).compactMap(UUID.init(uuidString:)))
            let unprotected = Set(
                try String.fetchAll(
                    db, sql: "SELECT id FROM clip WHERE \(ClipSafePresentation.isUnprotectedSQL())"
                ).compactMap(UUID.init(uuidString:)))
            return (protected, unprotected)
        }

        #expect(protectedIDs.isDisjoint(with: unprotectedIDs))
        for (id, shouldProtect) in expectedProtected {
            #expect(protectedIDs.contains(id) == shouldProtect)
            #expect(unprotectedIDs.contains(id) == !shouldProtect)
        }
    }

    @Test("Bare JWT and credit card clips never enqueue, upload, or take sync marks")
    func maskedKindsNeverSyncOrTakeDirtyMarks() async throws {
        let store = try makeStore()
        let board = try await store.createPinboard(name: "Work")
        let t1 = Date(timeIntervalSince1970: 1_750_000_000)

        let jwt = ClipItem(
            createdAt: t1, updatedAt: t1, kind: .jwt, preview: "●●●● w5c",
            contentHash: "jwt-hash", isSensitive: false)
        let card = ClipItem(
            createdAt: t1, updatedAt: t1, kind: .creditCard, preview: "●●●● 1111",
            contentHash: "card-hash", isSensitive: false)
        try await store.insert(jwt, content: .text("synthetic-jwt"))
        try await store.insert(card, content: .text("synthetic-card"))

        for (item, body) in [(jwt, "synthetic-jwt"), (card, "synthetic-card")] {
            func currentNeedsUpload() async throws -> Int? {
                try await store.writer.read { db in
                    try Int.fetchOne(
                        db, sql: "SELECT needsUpload FROM clip WHERE id = ?",
                        arguments: [item.id.uuidString])
                }
            }

            #expect(
                try await store.updateTitleIfEmptyAndCurrent(
                    id: item.id, title: "Auto", expectedText: body))
            #expect(try await currentNeedsUpload() == 0)
            try await store.markNeedsUpload(id: item.id)
            try await store.setPinned(id: item.id, true)
            try await store.assign(clipID: item.id, toBoard: board.id)
            try await store.updateTitle(id: item.id, title: "Token")
            _ = try await store.updateTitleIfEmpty(id: item.id, title: "Fallback")
            try await store.unassign(clipID: item.id, fromBoard: board.id)
            try await store.removeFromAllBoards(clipID: item.id)
            try await store.writer.write { db in
                try StoreSnapshotMerge.queueUpload(
                    item.id.uuidString, mark: UploadMark.restoredPin, isInserted: false, in: db)
            }
            if let editedAt = try await store.writer.read({ db in
                try Date.fetchOne(
                    db, sql: "SELECT updatedAt FROM clip WHERE id = ?",
                    arguments: [item.id.uuidString])
            }) {
                try await store.markSyncSkipped(id: item.id, editedAt: editedAt)
            }
            #expect(try await currentNeedsUpload() == 0)
            try await store.forgetAllSyncFields()

            #expect(try await currentNeedsUpload() == 0)
            #expect(try await store.pendingUpload(id: item.id) == nil)
            #expect(try await store.uploadState(id: item.id) == nil)
            #expect(ClipSyncBadgePolicy.forcesLocal(for: item))

            try await store.markUploaded(
                id: item.id, systemFields: Data([1, 2]), uploadedAt: t1.addingTimeInterval(5))
            #expect(try await store.systemFields(for: item.id) == nil)
        }

        #expect(try await store.pendingUploads().isEmpty)
        #expect(try await store.pendingUploadCount() == 0)
        #expect(try await store.pendingUploadIDs().isEmpty)
        #expect(
            Set(try await store.pendingDeletionRecordIDs())
                == [jwt.id.uuidString, card.id.uuidString])

        let plain = ClipItem(kind: .text, preview: "ordinary", contentHash: "plain-hash")
        #expect(!ClipSyncBadgePolicy.forcesLocal(for: plain))
    }

    @Test("Protected inbox deliveries never set needsUpload")
    func protectedInboxDeliveriesNeverSetNeedsUpload() async throws {
        let store = try makeStore()
        let inboxJWT = ClipItem(
            kind: .jwt, preview: "●●●● i1", contentHash: "inbox-jwt", isSensitive: false)
        let inboxCard = ClipItem(
            kind: .creditCard, preview: "●●●● i2", contentHash: "inbox-card", isSensitive: false)
        let inboxSensitive = ClipItem(
            kind: .text, preview: "●●●● i3", contentHash: "inbox-sec", isSensitive: true)
        for (deliveryID, inboxItem) in [
            ("d-jwt", inboxJWT), ("d-card", inboxCard), ("d-sec", inboxSensitive)
        ] {
            _ = try await store.insertInboxDelivery(
                id: deliveryID, item: inboxItem, content: .text("synthetic-inbox"))
            let inboxNeedsUpload = try await store.writer.read { db in
                try Int.fetchOne(
                    db, sql: "SELECT needsUpload FROM clip WHERE id = ?",
                    arguments: [inboxItem.id.uuidString])
            }
            #expect(inboxNeedsUpload == 0)
        }
        #expect(try await store.pendingUploads().isEmpty)
    }

    @Test("Remote masked-kind records are rejected and retracted; remote delete spares local JWT")
    func remoteMaskedKindsRejectedAndLocalSpared() async throws {
        let store = try makeStore()
        let base = Date(timeIntervalSince1970: 1_000_000)

        let remoteJWT = ClipItem(
            updatedAt: base, kind: .jwt, preview: "●●●● w5c", contentHash: "r-jwt",
            isSensitive: false)
        let remoteCard = ClipItem(
            updatedAt: base, kind: .creditCard, preview: "●●●● 1111", contentHash: "r-card",
            isSensitive: false)

        #expect(
            try await store.applyRemoteUpsert(
                remoteJWT, content: .text("remote-jwt"), systemFields: Data([1])) == false)
        let page = try await store.applyRemoteChanges(
            clips: [
                RemoteClipChange(
                    item: remoteCard, content: .text("remote-card"), systemFields: Data([2]),
                    boardIDs: [])
            ], boards: [], clipDeletions: [], boardDeletions: [])
        #expect(page.applied == 0 && page.skippedAsStale == 1 && page.failed == 0)
        #expect(try await store.items().isEmpty)
        #expect(
            Set(try await store.pendingDeletionRecordIDs())
                == [remoteJWT.id.uuidString, remoteCard.id.uuidString])

        let localJWT = ClipItem(
            updatedAt: base, kind: .jwt, preview: "●●●● a1b2", contentHash: "l-jwt",
            isSensitive: false)
        try await store.insert(localJWT, content: .text("local-jwt"))
        let overwrite = ClipItem(
            id: localJWT.id, updatedAt: base.addingTimeInterval(60), kind: .text, preview: "plain",
            contentHash: "p")
        #expect(
            try await store.applyRemoteUpsert(
                overwrite, content: .text("plain"), systemFields: Data([3])) == false)
        try await store.applyRemoteDeletion(recordID: localJWT.id.uuidString)
        #expect(try await store.content(for: localJWT.id) == .text("local-jwt"))
    }

    @Test("v37-local-masked-kinds tombstones prior synced JWT/card rows and keeps local rows")
    func v37RetractsPreviouslySyncedMaskedKinds() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("v37-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = GRDBClipboardStore(
            writer: try DatabaseQueue(), blobs: BlobStore(directory: directory))
        try store.migrate(upTo: GanchoDatabaseMigrator.Identifier.restoredMembership.rawValue)

        let jwtID = UUID()
        let cardID = UUID()
        let secretRestoredID = UUID()
        let skippedJWTID = UUID()
        let cleanJWTID = UUID()
        let plainID = UUID()
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        try await store.writer.write { db in
            func seed(id: UUID, kind: String, systemFields: Data?, needsUpload: Int) throws {
                try db.execute(
                    sql: """
                        INSERT INTO clip (
                            id, createdAt, updatedAt, kind, title, preview, contentHash,
                            isPinned, isSensitive, isArchived, isSnippet, uses,
                            syncSystemFields, needsUpload, contentText
                        ) VALUES (?, ?, ?, ?, '', 'preview', ?, 0, 0, 0, 0, 0, ?, ?, 'body')
                        """,
                    arguments: [
                        id.uuidString, now, now, kind, id.uuidString, systemFields, needsUpload
                    ])
            }
            try seed(id: jwtID, kind: "jwt", systemFields: Data([1, 2]), needsUpload: 0)
            try seed(id: cardID, kind: "creditCard", systemFields: nil, needsUpload: 1)
            try seed(id: secretRestoredID, kind: "secret", systemFields: nil, needsUpload: 2)
            try seed(id: skippedJWTID, kind: "jwt", systemFields: nil, needsUpload: -1)
            try seed(id: cleanJWTID, kind: "jwt", systemFields: nil, needsUpload: 0)
            try seed(id: plainID, kind: "text", systemFields: Data([3, 4]), needsUpload: 0)
        }

        try store.migrate()

        let tombstones = Set(try await store.pendingDeletionRecordIDs())
        #expect(tombstones == [jwtID.uuidString, cardID.uuidString, secretRestoredID.uuidString])
        #expect(try await store.systemFields(for: jwtID) == nil)
        #expect(try await store.systemFields(for: cardID) == nil)
        #expect(try await store.systemFields(for: secretRestoredID) == nil)
        #expect(try await store.systemFields(for: plainID) == Data([3, 4]))
        let skippedNeedsUpload = try await store.writer.read { db in
            try Int.fetchOne(
                db, sql: "SELECT needsUpload FROM clip WHERE id = ?",
                arguments: [skippedJWTID.uuidString])
        }
        #expect(skippedNeedsUpload == 0)
        #expect(try await store.content(for: jwtID) == .text("body"))
        #expect(try await store.content(for: cardID) == .text("body"))
        #expect(try await store.content(for: secretRestoredID) == .text("body"))
        #expect(try await store.content(for: skippedJWTID) == .text("body"))
        #expect(try await store.content(for: cleanJWTID) == .text("body"))
        #expect(try await store.pendingUploads().isEmpty)
    }

    @Test("Archive export with excludeSensitive omits non-sensitive bare JWTs")
    func archiveExportExcludesBareJWT() async throws {
        let store = try makeStore()
        let exportDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jwt-archive-\(UUID().uuidString).ganchoarchive")
        defer { try? FileManager.default.removeItem(at: exportDir) }

        let jwt = ClipItem(kind: .jwt, preview: "●●●● w5c", contentHash: "jwt", isSensitive: false)
        let plain = ClipItem(kind: .text, preview: "hello", contentHash: "plain")
        try await store.insert(jwt, content: .text("synthetic-jwt-body"))
        try await store.insert(plain, content: .text("hello"))

        let manifest = try await GanchoArchive.export(
            from: store, to: exportDir, options: .init(excludeSensitive: true))
        #expect(manifest.clipCount == 1)
        let clipsJSON = try String(
            contentsOf: exportDir.appendingPathComponent("clips.json"), encoding: .utf8)
        #expect(!clipsJSON.contains("synthetic-jwt-body"))
        #expect(clipsJSON.contains("hello"))
    }
}
