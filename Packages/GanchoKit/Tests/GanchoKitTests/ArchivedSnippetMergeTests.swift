import Foundation
import GRDB
import Testing

@testable import GanchoKit

/// Snippet status and keywords never sync, so after a key is lost the clips
/// iCloud brings back are plain. An edit keeps the content hash, so copying the
/// original again makes the edited clip a duplicate.
@Suite("ArchivedStoreRecovery — a merge never costs the archive an edit")
struct ArchivedSnippetMergeTests {
    private let now = Date()
    private let liveKey = String(repeating: "b2", count: 32)
    private let archiveKey = String(repeating: "a1", count: 32)

    private var keychain: KeychainPassphraseStore {
        KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: liveKey, sync: archiveKey))
    }

    /// The signature clip, 300 days old: past any history limit unless a snippet.
    private func signature(
        edited seconds: Double, change: (inout ClipRow) -> Void = { _ in }
    )
        -> ClipRow
    {
        var row = ClipRow(
            item: ClipItem(
                createdAt: now.addingTimeInterval(-300 * 86_400),
                updatedAt: now.addingTimeInterval(seconds), kind: .text, preview: "Regards",
                contentHash: "regards", sourceDeviceName: "Mac"))
        row.contentText = "Regards {name}"
        change(&row)
        return row
    }

    private func snippet(
        edited seconds: Double = 0, change: (inout ClipRow) -> Void = { _ in }
    )
        -> ClipRow
    {
        signature(edited: seconds) {
            $0.isSnippet = true
            $0.isLiteralText = true
            $0.keyword = ";sig"
            $0.title = "Signature"
            change(&$0)
        }
    }

    private struct Outcome {
        let summary: ArchivedStoreRecovery.MergeSummary
        let clip: ClipRow
        let atRisk: Int
        let isRetired: Bool
        let needsUpload: Bool
        /// Preview of the clip the shortcut `;sig` inserts.
        let keywordOwner: String?
    }

    /// Merges an archive that holds `archived` into a store that holds `live`.
    private func merge(_ archived: ClipRow, into live: ClipRow...) async throws -> Outcome {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-snippet-merge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = ".unreadable-\(Int(now.timeIntervalSince1970))-snip"
        let folder = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            let store = try GRDBClipboardStore(directory: folder, passphrase: archiveKey)
            try await store.writer.write { try archived.insert($0) }
        }
        let store = try GRDBClipboardStore(directory: directory, passphrase: liveKey)
        try await store.writer.write { db in
            for row in live { try row.insert(db) }
            try db.execute(sql: "UPDATE clip SET needsUpload = 0, isArchived = 1")
        }
        let archive = try #require(
            ArchivedStoreRecovery.discover(in: directory, keychain: keychain).first)
        let policy = RetentionPolicy(global: .month)
        let inspection = try await ArchivedStoreRecovery.inspectMerge(
            archive: archive, in: directory, into: store, policy: policy, now: now,
            keychain: keychain)
        let summary = try await ArchivedStoreRecovery.merge(
            archive: archive, in: directory, into: store, policy: policy, now: now,
            keychain: keychain)
        let (clip, needsUpload) = try await store.writer.read { db in
            (
                try #require(
                    try ClipRow.filter(Column("contentHash") == archived.contentHash).fetchOne(db)),
                try Bool.fetchOne(db, sql: "SELECT MAX(needsUpload) > 0 FROM clip") ?? false
            )
        }
        return Outcome(
            summary: summary, clip: clip, atRisk: inspection.atRiskProtectable,
            isRetired: !FileManager.default.fileExists(atPath: folder.path),
            needsUpload: needsUpload,
            keywordOwner: try await store.snippet(matchingKeyword: ";sig")?.preview)
    }

    @Test("A plain clip already here becomes the snippet the archive has", arguments: [0.0, -60])
    func plainClipBecomesSnippet(liveEdited: Double) async throws {
        let outcome = try await merge(snippet(), into: signature(edited: liveEdited))
        #expect(outcome.clip.isSnippet && outcome.clip.isLiteralText == true)
        #expect(outcome.clip.keyword == ";sig")
        #expect(outcome.clip.title == "Signature")
        #expect(!outcome.clip.isArchived)
        #expect(outcome.needsUpload)
        #expect(outcome.atRisk == 0)
        #expect(outcome.summary.clipsLeft == 0)
        #expect(outcome.isRetired)
    }

    @Test("A snippet already here keeps its own values and gains the ones it lacks")
    func snippetGainsOnlyWhatItLacks() async throws {
        let gained = try await merge(
            snippet(),
            into: snippet {
                $0.keyword = nil
                $0.isLiteralText = false
            })
        #expect(gained.clip.keyword == ";sig")
        #expect(gained.clip.isLiteralText == false)
        #expect(!gained.needsUpload)
        #expect(gained.isRetired)

        let kept = try await merge(
            snippet(),
            into: snippet {
                $0.keyword = ";bye"
                $0.title = "Goodbye"
            })
        #expect(kept.clip.keyword == ";bye")
        #expect(kept.clip.title == "Goodbye")
        #expect(kept.summary.clipsLeft == 1)
        #expect(!kept.isRetired)
    }

    @Test("A snippet that a newer clip or another text keeps out stays in the archive")
    func snippetLeftOutKeepsArchive() async throws {
        let copiedAgain = try await merge(snippet(), into: signature(edited: 60))
        let otherText = try await merge(
            snippet { $0.contentText = "Kind regards {name}" }, into: signature(edited: -60))
        for outcome in [copiedAgain, otherText] {
            #expect(!outcome.clip.isSnippet && outcome.clip.keyword == nil)
            #expect(outcome.clip.contentText == "Regards {name}")
            #expect(outcome.summary.clipsLeft == 1)
            #expect(!outcome.isRetired)
        }
    }

    @Test("An edited clip that a fresh copy keeps out stays in the archive")
    func editedClipKeepsArchive() async throws {
        for edited in [
            signature(edited: 0) { $0.contentText = "edited by hand" },
            signature(edited: 0) { $0.title = "My title" }
        ] {
            let outcome = try await merge(edited, into: signature(edited: 60))
            #expect(outcome.clip.contentText == "Regards {name}" && outcome.clip.title.isEmpty)
            #expect(outcome.summary.clipsLeft == 1)
            #expect(!outcome.isRetired)
        }
    }

    @Test("Clips that match retire the archive, and a missing title comes across")
    func ordinaryMergeRetiresArchive() async throws {
        let same = try await merge(signature(edited: 0), into: signature(edited: 60))
        #expect(!same.needsUpload)
        let titled = try await merge(
            signature(edited: 0) { $0.title = "My title" }, into: signature(edited: -60))
        #expect(titled.clip.title == "My title" && !titled.clip.isSnippet)
        for outcome in [same, titled] {
            #expect(outcome.summary.clipsLeft == 0)
            #expect(outcome.isRetired)
        }
    }

    @Test("A keyword in use here is not taken over")
    func usedKeywordStaysWithItsSnippet() async throws {
        var other = snippet {
            $0.contentHash = "new"
            $0.preview = "New"
            $0.keyword = ";SIG"
        }
        other.id = UUID().uuidString
        for outcome in [
            try await merge(snippet(), into: signature(edited: -60), other),
            try await merge(snippet(), into: other)
        ] {
            #expect(outcome.keywordOwner == "New")
            #expect(outcome.clip.isSnippet && outcome.clip.keyword == nil)
            #expect(outcome.summary.clipsLeft == 1)
            #expect(!outcome.isRetired)
        }
    }

    @Test("A secret takes and gives no snippet, so it still expires and never uploads")
    func secretsStayProtected() async throws {
        let recent = now.addingTimeInterval(-1)
        let liveSecret = try await merge(
            snippet(),
            into: signature(edited: -60) {
                $0.isSensitive = true
                $0.createdAt = recent
            })
        #expect(liveSecret.clip.isSensitive && !liveSecret.clip.isSnippet)
        let archivedSecret = try await merge(
            snippet { $0.isSensitive = true }, into: signature(edited: -60))
        #expect(archivedSecret.clip.title.isEmpty && archivedSecret.clip.keyword == nil)
        for outcome in [liveSecret, archivedSecret] {
            #expect(!outcome.needsUpload)
            #expect(outcome.summary.clipsLeft == 1)
            #expect(!outcome.isRetired)
        }
    }

    @Test("A backup restore brings the snippet back too")
    func backupRestoresSnippet() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-snippet-backup-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (source, target) = try (
            GRDBClipboardStore(directory: folder.appendingPathComponent("source")),
            GRDBClipboardStore(directory: folder.appendingPathComponent("target"))
        )
        let backup = folder.appendingPathComponent("backup")
        // The same instant on both sides: only the backup loses the fraction.
        let archived = snippet()
        let live = signature(edited: 0)
        try await source.writer.write { try archived.insert($0) }
        try await target.writer.write { try live.insert($0) }
        try await GanchoArchive.export(from: source, to: backup)
        _ = try await GanchoArchive.restore(from: backup, into: target)
        let clip = try await target.writer.read { try #require(try ClipRow.fetchOne($0)) }
        #expect(clip.isSnippet && clip.keyword == ";sig" && clip.title == "Signature")
    }

    @Test("A keyword cleared in the editor stays cleared after a restore", arguments: [false, true])
    func clearedKeywordStaysCleared(backupIsNewer: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-cleared-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try GRDBClipboardStore(directory: folder.appendingPathComponent("store"))
        let saved = snippet()
        let id = try #require(UUID(uuidString: saved.id))
        try await store.writer.write { try saved.insert($0) }
        let backup = folder.appendingPathComponent("backup")
        try await GanchoArchive.export(from: store, to: backup)
        if backupIsNewer {
            try await store.writer.write { db in
                try db.execute(
                    sql: "UPDATE clip SET updatedAt = ?", arguments: [now.addingTimeInterval(-60)])
            }
        }
        #expect(
            try await store.updateSnippetDraft(
                id: id, title: "Signature", text: "Regards {name}", keyword: " ",
                isLiteralText: true))
        #expect(try await store.item(id: id)?.keyword == nil)

        _ = try await GanchoArchive.restore(from: backup, into: store)
        #expect(try await store.item(id: id)?.keyword == nil)
        #expect(try await store.snippet(matchingKeyword: ";sig") == nil)

        // A backup of the cleared snippet carries the choice to another store.
        let cleared = folder.appendingPathComponent("cleared")
        try await GanchoArchive.export(from: store, to: cleared)
        let other = try GRDBClipboardStore(directory: folder.appendingPathComponent("other"))
        for source in [cleared, backup] {
            _ = try await GanchoArchive.restore(from: source, into: other)
        }
        #expect(try await other.item(id: id)?.keyword == nil)

        #expect(
            try await store.updateSnippetDraft(
                id: id, title: "Signature", text: "Regards {name}", keyword: ";new",
                isLiteralText: true))
        #expect(try await store.snippet(matchingKeyword: ";new")?.id == id)
    }

    @Test("A cleared keyword stays in the archive, and one cleared there is nothing to add")
    func clearedKeywordInArchive() async throws {
        let clearedHere = try await merge(snippet(), into: snippet { $0.keyword = "" })
        #expect(clearedHere.keywordOwner == nil)
        #expect(clearedHere.summary.clipsLeft == 1)
        #expect(!clearedHere.isRetired)

        let clearedThere = try await merge(snippet { $0.keyword = "" }, into: snippet())
        #expect(clearedThere.keywordOwner == "Regards")
        #expect(clearedThere.summary.clipsLeft == 0)
        #expect(clearedThere.isRetired)
    }

    @Test("Two archived snippets sharing a keyword never produce duplicate keywords in one merge")
    func duplicateKeywordsWithinSingleMerge() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-dup-kw-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try GRDBClipboardStore(directory: folder)
        let first = snippet {
            $0.id = UUID().uuidString
            $0.contentHash = "kw-1"
            $0.preview = "First"
            $0.contentText = "First {name}"
            $0.keyword = ";dup"
        }
        let second = snippet {
            $0.id = UUID().uuidString
            $0.contentHash = "kw-2"
            $0.preview = "Second"
            $0.contentText = "Second {name}"
            $0.keyword = ";DUP"
        }
        let summary = try await StoreSnapshotMerge.merge(
            clips: [first, second], boards: [], memberships: [], into: store, now: now)
        #expect(summary.inserted == 2)
        #expect(summary.clipsLeft == 1)
        let keywords = try await store.writer.read { db in
            try String.fetchAll(
                db, sql: "SELECT keyword FROM clip WHERE isSnippet = 1 AND keyword IS NOT NULL")
        }
        #expect(keywords.count == 1)
    }
}
