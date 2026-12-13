import CloudKit
import CryptoKit
import Foundation
import GanchoKit

/// Translates between `ClipItem` (+ content) and `CKRecord`. This is the
/// only file that knows CloudKit's record shape — get it right ONCE, because
/// promoting the schema to the CloudKit production environment is one-way.
///
/// Privacy: everything that can carry clipboard content — `contentText`,
/// `preview`, `title` — goes in `encryptedValues` (end-to-end encrypted in
/// the private database). Binary payloads ride a `CKAsset` (encrypted at
/// rest by CloudKit) with a configurable size ceiling. Metadata needed for
/// ordering/conflict (kind, hashes, timestamps, flags) stays in plain
/// fields — it is not content. The field-by-field rationale lives in
/// docs/SECURITY-MODEL.md ("Sync record: encrypted vs plain").
public enum ClipRecordMapper {
    public static let recordType = "Clip"
    public static let zoneName = "ClipsZone"
    /// Skip syncing payloads larger than this (local-only, never uploaded empty).
    public static let defaultMaxAssetBytes = 50 * 1024 * 1024
    /// Text payloads above this UTF-8 ceiling spill into a `CKAsset` so records
    /// stay safely below CloudKit's 1 MB per-record limit.
    public static let maxInlineTextBytes = 700 * 1024
    static let textAssetTypeIdentifier = "public.utf8-plain-text"

    /// Builds (or updates) the CKRecord for a clip. Pass the archived system
    /// fields to preserve the record's change tag on update; nil mints a new
    /// record. Returns nil only if the system fields fail to unarchive.
    public static func record(
        for item: ClipItem,
        content: ClipContent?,
        systemFields: Data?,
        zoneID: CKRecordZone.ID,
        maxAssetBytes: Int = defaultMaxAssetBytes,
        boardIDs: [UUID] = []
    ) -> CKRecord? {
        let record: CKRecord
        if let systemFields {
            guard let unarchived = decodeSystemFields(systemFields) else { return nil }
            record = unarchived
        } else {
            let id = CKRecord.ID(recordName: item.id.uuidString, zoneID: zoneID)
            record = CKRecord(recordType: recordType, recordID: id)
        }

        // Plain metadata (ordering, conflict, structure — not content).
        record["kind"] = item.kind.rawValue
        record["contentHash"] = item.contentHash
        record["createdAt"] = item.createdAt
        record["updatedAt"] = item.updatedAt
        record["lastUsedAt"] = item.lastUsedAt
        record["expiresAt"] = item.expiresAt
        record["sourceAppBundleID"] = item.sourceAppBundleID
        record["sourceDeviceName"] = item.sourceDeviceName
        record["isPinned"] = item.isPinned ? 1 : 0
        record["isSensitive"] = item.isSensitive ? 1 : 0
        record["tags"] =
            (try? String(data: JSONEncoder().encode(item.tags), encoding: .utf8))
            ?? "[]"
        // Board membership is structural (which collections a clip is in), not
        // content — so it rides a plain field. Board names sync separately.
        record["boardIDs"] = boardIDs.map(\.uuidString)

        // Content + anything derived from it → encrypted.
        record.encryptedValues["title"] = item.title
        record.encryptedValues["preview"] = item.preview
        // Lengths of a merged clip's parts reveal its shape, so they ride encrypted.
        record.encryptedValues["parts"] = item.parts?.encoded

        guard
            encodeContent(
                content, into: record, maxAssetBytes: maxAssetBytes,
                maxInlineTextBytes: maxInlineTextBytes)
        else { return nil }
        return record
    }

    private static func encodeContent(
        _ content: ClipContent?,
        into record: CKRecord,
        maxAssetBytes: Int,
        maxInlineTextBytes: Int
    ) -> Bool {
        switch content {
        case .text(let text):
            let utf8Count = text.utf8.count
            if utf8Count <= maxInlineTextBytes {
                record.encryptedValues["contentText"] = text
                record.encryptedValues["contentAssetKey"] = nil
                record["contentTypeIdentifier"] = nil
                // A rich clip merged into plain text keeps its record, and decoding prefers the asset.
                record["contentAsset"] = nil
                return true
            }
            guard utf8Count <= maxAssetBytes,
                let sealed = sealTextAsset(text),
                let asset = makeAsset(sealed.ciphertext)
            else { return false }
            record.encryptedValues["contentText"] = nil
            record.encryptedValues["contentAssetKey"] = sealed.keyData
            record["contentTypeIdentifier"] = textAssetTypeIdentifier
            record["contentAsset"] = asset
            return true
        case .fileReferences(let paths):
            let joined = paths.joined(separator: "\n")
            guard joined.utf8.count <= maxInlineTextBytes else { return false }
            record.encryptedValues["contentText"] = joined
            record.encryptedValues["contentAssetKey"] = nil
            record["contentTypeIdentifier"] = "public.file-url"
            record["contentAsset"] = nil
            return true
        case .binary(let data, let typeIdentifier):
            guard data.count <= maxAssetBytes, let asset = makeAsset(data) else { return false }
            record.encryptedValues["contentText"] = nil
            record.encryptedValues["contentAssetKey"] = nil
            record["contentTypeIdentifier"] = typeIdentifier
            record["contentAsset"] = asset
            return true
        case nil:
            return true
        }
    }

    private static func sealTextAsset(_ text: String) -> (ciphertext: Data, keyData: Data)? {
        let key = SymmetricKey(size: .bits256)
        guard let sealed = try? ChaChaPoly.seal(Data(text.utf8), using: key) else { return nil }
        let keyData = key.withUnsafeBytes { Data($0) }
        return (sealed.combined, keyData)
    }

    private static func openTextAsset(_ data: Data, keyData: Data?) -> String? {
        if let keyData {
            guard let box = try? ChaChaPoly.SealedBox(combined: data),
                let plain = try? ChaChaPoly.open(box, using: SymmetricKey(data: keyData))
            else {
                return nil
            }
            return String(data: plain, encoding: .utf8)
        }
        return String(data: data, encoding: .utf8)
    }

    /// True when `content` cannot fit inside the CloudKit record/asset budget
    /// even after spilling large text into a sealed `CKAsset`.
    public static func exceedsSyncLimit(
        _ content: ClipContent?,
        maxAssetBytes: Int = defaultMaxAssetBytes
    ) -> Bool {
        switch content {
        case .text(let text):
            let count = text.utf8.count
            return count > maxInlineTextBytes && count > maxAssetBytes
        case .fileReferences(let paths):
            return paths.joined(separator: "\n").utf8.count > maxInlineTextBytes
        case .binary(let data, _):
            return data.count > maxAssetBytes
        case nil:
            return false
        }
    }

    /// Decodes a fetched record into a clip + its content. Returns nil for a
    /// record whose name is not a clip UUID.
    public static func decode(_ record: CKRecord) -> (item: ClipItem, content: ClipContent?)? {
        guard let id = UUID(uuidString: record.recordID.recordName) else { return nil }

        let item = ClipItem(
            id: id,
            createdAt: record["createdAt"] as? Date ?? .now,
            updatedAt: record["updatedAt"] as? Date ?? .now,
            lastUsedAt: record["lastUsedAt"] as? Date,
            kind: ClipContentKind(rawValue: record["kind"] as? String ?? "") ?? .text,
            title: record.encryptedValues["title"] as? String ?? "",
            preview: record.encryptedValues["preview"] as? String ?? "",
            contentHash: record["contentHash"] as? String ?? "",
            sourceAppBundleID: record["sourceAppBundleID"] as? String,
            sourceDeviceName: record["sourceDeviceName"] as? String,
            isPinned: (record["isPinned"] as? Int ?? 0) == 1,
            isSensitive: (record["isSensitive"] as? Int ?? 0) == 1,
            expiresAt: record["expiresAt"] as? Date,
            tags: decodeTags(record["tags"] as? String),
            parts: ClipParts(encoded: record.encryptedValues["parts"] as? String))

        let content: ClipContent?
        if let asset = record["contentAsset"] as? CKAsset, let url = asset.fileURL,
            let data = try? Data(contentsOf: url)
        {
            let typeIdentifier = record["contentTypeIdentifier"] as? String ?? "public.data"
            if typeIdentifier == textAssetTypeIdentifier,
                let text = openTextAsset(
                    data, keyData: record.encryptedValues["contentAssetKey"] as? Data)
            {
                content = .text(text)
            } else {
                content = .binary(data: data, typeIdentifier: typeIdentifier)
            }
        } else if record["contentTypeIdentifier"] as? String == "public.file-url",
            let joined = record.encryptedValues["contentText"] as? String
        {
            content = .fileReferences(joined.split(separator: "\n").map(String.init))
        } else if let text = record.encryptedValues["contentText"] as? String {
            content = .text(text)
        } else {
            content = nil
        }
        return (item, content)
    }

    /// The board ids a synced clip belongs to. Membership rides the clip
    /// record; board metadata (name, glyph) syncs separately as a `Board`
    /// record, so an unknown id here resolves to a placeholder until that
    /// arrives.
    public static func boardIDs(from record: CKRecord) -> [UUID] {
        (record["boardIDs"] as? [String])?.compactMap { UUID(uuidString: $0) } ?? []
    }

    /// Archives a record's system fields (change tag etc.) for persistence.
    public static func encodeSystemFields(_ record: CKRecord) -> Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        return coder.encodedData
    }

    static func decodeSystemFields(_ data: Data) -> CKRecord? {
        guard let coder = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        coder.requiresSecureCoding = true
        let record = CKRecord(coder: coder)
        coder.finishDecoding()
        return record
    }

    // MARK: - CKAsset staging
    //
    // A CKAsset's payload must live in a file CloudKit reads later, at batch
    // send time — so `makeAsset` cannot delete it, and CloudKit never deletes
    // the caller's source file either. Left alone, every synced binary clip
    // would strand an UNENCRYPTED copy of its content in tmp, outside the
    // SQLCipher + AES-GCM boundary the rest of the store maintains. The
    // staging lifecycle closes that hole: assets stage in one dedicated
    // directory, the sync adapter deletes each record's file the moment
    // CloudKit reports it sent, and a start-time sweep reaps stragglers from
    // crashed or failed sends.
    //
    // Staged files are deliberately NOT wrapped in `SealedEnvelope`: CloudKit
    // uploads the staged file's bytes VERBATIM as the asset payload, so a
    // sealed file would sync ciphertext — undecryptable on the receiving
    // device — as the clip's content (and `decode` reads the fetched asset
    // from CloudKit-managed storage, expecting the original bytes). CloudKit
    // already encrypts CKAsset payloads in transit and at rest server-side;
    // the local plaintext window is bounded by the lifecycle above.

    /// The directory `makeAsset` stages binary payloads in. Everything in it
    /// is plaintext clip content awaiting upload — transient by contract.
    public static var assetStagingDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-ck-assets", isDirectory: true)
    }

    /// Deletes the staged file behind a record's `contentAsset`, if the asset
    /// points into ``assetStagingDirectory``. Call once CloudKit no longer
    /// needs the file (the record was reported sent). Assets on *fetched*
    /// records live in CloudKit-managed storage and are left alone.
    public static func removeStagedAsset(for record: CKRecord) {
        guard let asset = record["contentAsset"] as? CKAsset, let url = asset.fileURL else {
            return
        }
        // Resolve symlinks before comparing: temporaryDirectory routes through
        // /var → /private/var on Darwin, and the CKAsset may hand back either
        // form. Only files strictly inside the staging directory are deleted.
        let staging = assetStagingDirectory.resolvingSymlinksInPath().standardizedFileURL
        let file = url.resolvingSymlinksInPath().standardizedFileURL
        guard file.deletingLastPathComponent().path == staging.path else { return }
        try? FileManager.default.removeItem(at: file)
    }

    /// Removes staged assets older than `maxAge` — files orphaned by a crash
    /// or a failed send between staging and the sent-record event. Recent
    /// files are left alone: they may belong to a batch CloudKit has not read
    /// yet, and deleting one would drop its upload.
    public static func sweepStagedAssets(olderThan maxAge: TimeInterval = 3600) {
        let fileManager = FileManager.default
        guard
            let files = try? fileManager.contentsOfDirectory(
                at: assetStagingDirectory,
                includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        for file in files {
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey])
            guard let modified = values?.contentModificationDate else { continue }
            if Date.now.timeIntervalSince(modified) > maxAge {
                try? fileManager.removeItem(at: file)
            }
        }
    }

    private static func makeAsset(_ data: Data) -> CKAsset? {
        let directory = assetStagingDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("gancho-asset-\(UUID().uuidString)")
        guard (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        return CKAsset(fileURL: url)
    }

    private static func decodeTags(_ json: String?) -> [String] {
        guard let json, let data = json.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([String].self, from: data)) ?? []
    }
}
