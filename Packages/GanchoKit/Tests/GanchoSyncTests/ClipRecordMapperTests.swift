import CloudKit
import Foundation
import GanchoKit
import Testing

@testable import GanchoSync

@Suite("CKRecord mapping — schema, encryption, assets, conflict")
struct ClipRecordMapperTests {
    private let zoneID = CKRecordZone.ID(
        zoneName: ClipRecordMapper.zoneName, ownerName: CKCurrentUserDefaultName)

    private let png = Data(
        base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
    )!

    @Test("Text clip round-trips through a record")
    func textRoundTrip() throws {
        let item = ClipItem(
            kind: .url, title: "Example", preview: "https://example.com",
            contentHash: "h1", sourceAppBundleID: "com.apple.Safari", tags: ["web"])
        let record = try #require(
            ClipRecordMapper.record(
                for: item, content: .text("https://example.com/full"), systemFields: nil,
                zoneID: zoneID))
        let decoded = try #require(ClipRecordMapper.decode(record))

        #expect(decoded.item.id == item.id)
        #expect(decoded.item.kind == .url)
        #expect(decoded.item.title == "Example")
        #expect(decoded.item.contentHash == "h1")
        #expect(decoded.item.tags == ["web"])
        #expect(decoded.content == .text("https://example.com/full"))
        #expect(record.recordType == ClipRecordMapper.recordType)
        #expect(record.recordID.recordName == item.id.uuidString)
    }

    @Test("A clip's board membership rides its record")
    func clipBoardMembershipRoundTrips() throws {
        let item = ClipItem(preview: "in two boards", contentHash: "h")
        let a = UUID()
        let b = UUID()
        let record = try #require(
            ClipRecordMapper.record(
                for: item, content: .text("x"), systemFields: nil, zoneID: zoneID,
                boardIDs: [a, b]))
        #expect(Set(ClipRecordMapper.boardIDs(from: record)) == Set([a, b]))
        // Absent field decodes to an empty set, not a crash.
        let bare = try #require(
            ClipRecordMapper.record(
                for: item, content: .text("x"), systemFields: nil, zoneID: zoneID))
        #expect(ClipRecordMapper.boardIDs(from: bare).isEmpty)
    }

    @Test("A board round-trips through its record")
    func boardRoundTrips() throws {
        let boardsZone = CKRecordZone.ID(
            zoneName: BoardRecordMapper.zoneName, ownerName: CKCurrentUserDefaultName)
        let board = Pinboard(name: "Work", sfSymbol: "briefcase", sortIndex: 3)
        let record = try #require(
            BoardRecordMapper.record(for: board, systemFields: nil, zoneID: boardsZone))
        let decoded = try #require(BoardRecordMapper.decode(record))
        #expect(decoded.id == board.id)
        #expect(decoded.name == "Work")
        #expect(decoded.sfSymbol == "briefcase")
        #expect(decoded.sortIndex == 3)
        #expect(decoded.isSystem == false)
        #expect(record.recordType == BoardRecordMapper.recordType)
    }

    @Test("Board color rides plain fields, emoji rides encryptedValues (v17)")
    func boardIdentityRoundTrips() throws {
        let boardsZone = CKRecordZone.ID(
            zoneName: BoardRecordMapper.zoneName, ownerName: CKCurrentUserDefaultName)
        let board = Pinboard(name: "Design", colorHex: "#34C759", emoji: "🎨")
        let record = try #require(
            BoardRecordMapper.record(for: board, systemFields: nil, zoneID: boardsZone))
        // colorHex is a fixed-palette token — plain; emoji is a user choice —
        // encrypted alongside the name.
        #expect(record["colorHex"] as? String == "#34C759")
        #expect(record["emoji"] == nil)
        #expect(record.encryptedValues["emoji"] as? String == "🎨")

        let decoded = try #require(BoardRecordMapper.decode(record))
        #expect(decoded.colorHex == "#34C759")
        #expect(decoded.emoji == "🎨")
    }

    @Test("A pre-v17 board record (no color/emoji) decodes cleanly")
    func boardWithoutIdentityDecodes() throws {
        let boardsZone = CKRecordZone.ID(
            zoneName: BoardRecordMapper.zoneName, ownerName: CKCurrentUserDefaultName)
        let board = Pinboard(name: "Legacy")
        let record = try #require(
            BoardRecordMapper.record(for: board, systemFields: nil, zoneID: boardsZone))
        let decoded = try #require(BoardRecordMapper.decode(record))
        #expect(decoded.colorHex == nil)
        #expect(decoded.emoji == nil)
    }

    @Test("Device provenance rides a plain field and survives the round trip")
    func deviceProvenanceRoundTrips() throws {
        let item = ClipItem(
            preview: "stamped", contentHash: "h7", sourceDeviceName: "Johnny's Mac")
        let record = try #require(
            ClipRecordMapper.record(
                for: item, content: .text("stamped"), systemFields: nil, zoneID: zoneID))

        // Plain on purpose (docs/SECURITY-MODEL.md): dedupe and the detail
        // view need it without decryption. Production already has it plain.
        #expect(record["sourceDeviceName"] as? String == "Johnny's Mac")
        #expect(record.encryptedValues["sourceDeviceName"] == nil)

        let decoded = try #require(ClipRecordMapper.decode(record))
        #expect(decoded.item.sourceDeviceName == "Johnny's Mac")

        // A record from a pre-stamp device decodes to nil, not "".
        let bare = try #require(
            ClipRecordMapper.record(
                for: ClipItem(preview: "old", contentHash: "h8"),
                content: .text("old"), systemFields: nil, zoneID: zoneID))
        let bareDecoded = try #require(ClipRecordMapper.decode(bare))
        #expect(bareDecoded.item.sourceDeviceName == nil)
    }

    @Test("Content and preview live in encryptedValues, never plain fields")
    func contentIsEncrypted() throws {
        let item = ClipItem(preview: "secret preview", contentHash: "h")
        let record = try #require(
            ClipRecordMapper.record(
                for: item, content: .text("the secret body"), systemFields: nil, zoneID: zoneID))

        // Plain accessor must NOT expose content/preview…
        #expect(record["contentText"] == nil)
        #expect(record["preview"] == nil)
        // …it lives in the encrypted bag.
        #expect(record.encryptedValues["contentText"] as? String == "the secret body")
        #expect(record.encryptedValues["preview"] as? String == "secret preview")
        // Metadata stays plain (needed for conflict/ordering).
        #expect(record["kind"] as? String == "text")
    }

    @Test("Image clip rides a CKAsset and round-trips")
    func imageRoundTrip() throws {
        let item = ClipItem(kind: .image, preview: "Image", contentHash: "h2")
        let record = try #require(
            ClipRecordMapper.record(
                for: item, content: .binary(data: png, typeIdentifier: "public.png"),
                systemFields: nil, zoneID: zoneID))
        #expect(record["contentAsset"] is CKAsset)
        let decoded = try #require(ClipRecordMapper.decode(record))
        #expect(decoded.content == .binary(data: png, typeIdentifier: "public.png"))
    }

    @Test("A clip that became text drops its asset, which decoding would prefer")
    func textContentClearsAsset() throws {
        let item = ClipItem(preview: "Merged", contentHash: "h4")
        let rich = try #require(
            ClipRecordMapper.record(
                for: item, content: .binary(data: png, typeIdentifier: "public.rtf"),
                systemFields: nil, zoneID: zoneID))
        #expect(rich["contentAsset"] is CKAsset)
        let systemFields = ClipRecordMapper.encodeSystemFields(rich)
        let plain = try #require(
            ClipRecordMapper.record(
                for: item, content: .text("Ana\nB"), systemFields: systemFields, zoneID: zoneID))
        #expect(plain.changedKeys().contains("contentAsset"))
        #expect(plain["contentAsset"] == nil)
        let decoded = try #require(ClipRecordMapper.decode(plain))
        #expect(decoded.content == .text("Ana\nB"))
    }

    @Test("Binary over the size limit is marked local-only instead of uploading empty")
    func oversizeBinaryIsLocalOnly() throws {
        let item = ClipItem(kind: .image, preview: "Big", contentHash: "h3")
        let record = ClipRecordMapper.record(
            for: item, content: .binary(data: png, typeIdentifier: "public.png"),
            systemFields: nil, zoneID: zoneID, maxAssetBytes: 1)
        #expect(record == nil, "oversized binaries must stay local-only, never empty records")
    }

    @Test("Text above 700 KB spills into a CKAsset instead of encryptedValues and round-trips")
    func largeTextSpillsToCKAsset() throws {
        let largeText = String(repeating: "a", count: ClipRecordMapper.maxInlineTextBytes + 4_096)
        let item = ClipItem(kind: .text, preview: "Large log", contentHash: "h-large")
        let record = try #require(
            ClipRecordMapper.record(
                for: item, content: .text(largeText), systemFields: nil, zoneID: zoneID))
        defer { ClipRecordMapper.removeStagedAsset(for: record) }

        #expect(
            record.encryptedValues["contentText"] == nil,
            "oversized text must not sit in encryptedValues where CloudKit rejects >1 MB records")
        #expect(record["contentAsset"] is CKAsset)
        #expect(record.encryptedValues["contentAssetKey"] is Data)
        #expect(
            record["contentTypeIdentifier"] as? String == ClipRecordMapper.textAssetTypeIdentifier)

        // Asset bytes on disk are encrypted (not raw plaintext).
        if let asset = record["contentAsset"] as? CKAsset, let url = asset.fileURL,
            let rawAsset = try? Data(contentsOf: url)
        {
            #expect(rawAsset != Data(largeText.utf8))
        }

        let decoded = try #require(ClipRecordMapper.decode(record))
        #expect(decoded.content == .text(largeText))

        // Text exceeding maxAssetBytes stays local-only, and exceedsSyncLimit agrees
        // even when maxAssetBytes < maxInlineTextBytes.
        let tooLarge = ClipRecordMapper.record(
            for: item, content: .text(largeText), systemFields: nil, zoneID: zoneID,
            maxAssetBytes: ClipRecordMapper.maxInlineTextBytes + 100)
        #expect(tooLarge == nil)
        #expect(
            ClipRecordMapper.exceedsSyncLimit(
                .text(largeText), maxAssetBytes: ClipRecordMapper.maxInlineTextBytes + 100))
        #expect(!ClipRecordMapper.exceedsSyncLimit(.text("tiny"), maxAssetBytes: 1))
    }

    @Test("markSyncSkipped clears needsUpload only when updatedAt still matches")
    func markSyncSkippedRespectsConcurrentEdit() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-skip-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try GRDBClipboardStore(directory: dir)
        let t0 = Date(timeIntervalSince1970: 10_000)
        let item = ClipItem(createdAt: t0, updatedAt: t0, kind: .text, preview: "big")
        try await store.insert(item, content: .text("big"))
        try await store.markNeedsUpload(id: item.id)

        // Stale revision does not clear a newer edit.
        try await store.markSyncSkipped(id: item.id, expectedUpdatedAt: t0.addingTimeInterval(-5))
        #expect(try await store.pendingUploadIDs().contains(item.id))

        // Matching revision clears needsUpload cleanly.
        try await store.markSyncSkipped(id: item.id, expectedUpdatedAt: t0)
        #expect(try await !store.pendingUploadIDs().contains(item.id))
    }

    @Test("System fields archive and restore the record identity")
    func systemFieldsRoundTrip() throws {
        let item = ClipItem(preview: "x", contentHash: "h")
        let first = try #require(
            ClipRecordMapper.record(
                for: item, content: .text("x"), systemFields: nil, zoneID: zoneID)
        )
        let archived = ClipRecordMapper.encodeSystemFields(first)
        // Rebuild from the archived fields — same record identity preserved.
        let rebuilt = try #require(
            ClipRecordMapper.record(
                for: item, content: .text("x"), systemFields: archived, zoneID: zoneID))
        #expect(rebuilt.recordID == first.recordID)
    }

    @Test("Binary assets stage in the dedicated subdir and are removed on sent")
    func assetStagingLifecycle() throws {
        let item = ClipItem(kind: .image, preview: "Image", contentHash: "h5")
        let record = try #require(
            ClipRecordMapper.record(
                for: item, content: .binary(data: png, typeIdentifier: "public.png"),
                systemFields: nil, zoneID: zoneID))
        let asset = try #require(record["contentAsset"] as? CKAsset)
        let url = try #require(asset.fileURL)
        #expect(
            url.deletingLastPathComponent().resolvingSymlinksInPath().path
                == ClipRecordMapper.assetStagingDirectory.resolvingSymlinksInPath().path,
            "plaintext bytes stage only in the dedicated directory")
        #expect(FileManager.default.fileExists(atPath: url.path))

        // The sent-record hook deletes exactly this record's staged file.
        ClipRecordMapper.removeStagedAsset(for: record)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("The staging sweep reaps stale files and spares fresh ones")
    func stagedAssetSweep() throws {
        let directory = ClipRecordMapper.assetStagingDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stale = directory.appendingPathComponent("gancho-asset-\(UUID().uuidString)")
        let fresh = directory.appendingPathComponent("gancho-asset-\(UUID().uuidString)")
        try png.write(to: stale)
        try png.write(to: fresh)
        defer { try? FileManager.default.removeItem(at: fresh) }
        // Backdate the stale file past the sweep age, as a crashed send would.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: stale.path)

        ClipRecordMapper.sweepStagedAssets(olderThan: 3600)

        #expect(!FileManager.default.fileExists(atPath: stale.path), "the orphan is reaped")
        #expect(FileManager.default.fileExists(atPath: fresh.path), "an in-flight file survives")
    }

    @Test("removeStagedAsset never touches a file outside the staging directory")
    func removeStagedAssetIgnoresForeignFiles() throws {
        let foreign = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-foreign-\(UUID().uuidString)")
        try png.write(to: foreign)
        defer { try? FileManager.default.removeItem(at: foreign) }
        let item = ClipItem(kind: .image, preview: "Image", contentHash: "h6")
        let record = try #require(
            ClipRecordMapper.record(for: item, content: nil, systemFields: nil, zoneID: zoneID))
        // A fetched record's asset lives in CloudKit-managed storage, not ours.
        record["contentAsset"] = CKAsset(fileURL: foreign)

        ClipRecordMapper.removeStagedAsset(for: record)

        #expect(FileManager.default.fileExists(atPath: foreign.path))
    }

    @Test("A merged clip's parts ride encrypted and round-trip")
    func partsRideEncrypted() throws {
        let parts = ClipParts(separator: .comma, lengths: [3, 4])
        let item = ClipItem(kind: .text, contentHash: "p", parts: parts)
        let record = try #require(
            ClipRecordMapper.record(
                for: item, content: .text("Ana, Cra."), systemFields: nil, zoneID: zoneID))
        #expect(record["parts"] == nil)
        #expect(record.encryptedValues["parts"] as? String == parts.encoded)
        #expect(ClipRecordMapper.decode(record)?.item.parts == parts)

        let plain = try #require(
            ClipRecordMapper.record(
                for: ClipItem(contentHash: "q"), content: .text("x"), systemFields: nil,
                zoneID: zoneID))
        #expect(ClipRecordMapper.decode(plain)?.item.parts == nil)
    }
}
