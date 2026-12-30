import Foundation
import GRDB

/// Free-tier ceiling for the curated library (the merge decision: Free
/// includes 20 snippets).
public enum SnippetLimits {
    public static let freeMaxSnippets = 20
    /// The first point where repeated use has proven enough value to offer
    /// permanent curation. Equality, rather than `>=`, makes the nudge one-shot.
    public static let promotionSuggestionUseThreshold = 3

    public static func canPromote(currentSnippetCount: Int, isPro: Bool) -> Bool {
        isPro || currentSnippetCount < freeMaxSnippets
    }
}

extension GRDBClipboardStore {
    /// The bridge between worlds: one gesture turns an ephemeral clip into
    /// a permanent snippet (optionally titled). Exempt from retention and
    /// archiving by schema.
    public func promoteToSnippet(id: UUID, title: String? = nil) async throws {
        try await writer.write { db in
            guard let existing = try ClipRow.fetchOne(db, key: id.uuidString) else { return }
            let isLiteralText: Bool
            if existing.isSnippet {
                isLiteralText = existing.isLiteralText ?? false
            } else {
                let kind = ClipContentKind(rawValue: existing.kind) ?? .text
                isLiteralText = SnippetTemplate.shouldDefaultToLiteral(
                    kind: kind, text: existing.contentText ?? "")
            }
            if let title {
                try db.execute(
                    sql: """
                        UPDATE clip
                        SET isSnippet = 1, isLiteralText = ?, title = ?, updatedAt = ?
                        WHERE id = ?
                        """,
                    arguments: [isLiteralText, title, Date(), id.uuidString])
            } else {
                try db.execute(
                    sql: """
                        UPDATE clip SET isSnippet = 1, isLiteralText = ?, updatedAt = ?
                        WHERE id = ?
                        """,
                    arguments: [isLiteralText, Date(), id.uuidString])
            }
        }
    }

    /// Back to plain history (retention applies again).
    public func demoteFromSnippet(id: UUID) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE clip SET isSnippet = 0, updatedAt = ? WHERE id = ?",
                arguments: [Date(), id.uuidString])
        }
    }

    public func snippets() async throws -> [ClipItem] {
        try await writer.read { db in
            try ClipRow.select(ClipRow.metadataColumns)
                .filter(Column("isSnippet") == true)
                .order(Column("updatedAt").desc)
                .fetchAll(db).map(\.item)
        }
    }

    public func snippetCount() async throws -> Int {
        try await writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM clip WHERE isSnippet = 1") ?? 0
        }
    }

    /// Tier-1 enrichment: sets the title without touching content. Flags
    /// `needsUpload` so the on-device smart title reaches the other devices —
    /// enrichment runs per-device, but its FRUITS (title/OCR) sync.
    public func updateTitle(id: UUID, title: String) async throws {
        try await writer.write { db in
            try db.execute(
                sql:
                    "UPDATE clip SET title = ?, updatedAt = ?, needsUpload = CASE WHEN \(ClipSafePresentation.isUnprotectedSQL()) THEN \(UploadMark.queued) ELSE 0 END WHERE id = ?",
                arguments: [title, Date(), id.uuidString])
        }
    }

    /// Generated titles are opportunistic enrichment, never authority over a
    /// user's curation. The predicate and write share one transaction so a
    /// manual title saved while the model was running always wins the race.
    @discardableResult
    public func updateTitleIfEmpty(id: UUID, title: String) async throws -> Bool {
        try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE clip SET title = ?, updatedAt = ?,
                        needsUpload = CASE WHEN \(ClipSafePresentation.isUnprotectedSQL()) THEN \(UploadMark.queued) ELSE 0 END
                    WHERE id = ? AND title = ''
                    """,
                arguments: [title, Date(), id.uuidString])
            return db.changesCount == 1
        }
    }

    /// OCR enrichment for image clips: extracted text lands in contentText
    /// (FTS-indexed → screenshots become searchable) without altering the
    /// preview or the blob. Device-local: a binary clip's record never carries
    /// contentText, so the write neither bumps the revision nor queues an
    /// upload that would re-send the asset unchanged.
    public func attachExtractedText(id: UUID, text: String) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE clip SET contentText = ? WHERE id = ?",
                arguments: [text, id.uuidString])
        }
    }

    /// Edits a non-sensitive text-backed clip and recomputes its preview. The
    /// hash is left as-is on purpose: edits are curation, and re-copying the
    /// original must still dedupe against this row. Invalidates the stale
    /// semantic vector and flags `needsUpload` for cross-device propagation.
    /// The SQL predicates repeat the controller guards atomically so a row that
    /// becomes sensitive or binary while an editor is open cannot be replaced.
    public func updateClipText(id: UUID, text: String) async throws {
        // The rejected-kind list is derived from the shared editability policy
        // so the SQL belt can never drift from the app-layer guard — critically,
        // it excludes every masked-preview kind (secret/card/JWT), not just the
        // few a bare `isSensitive` check happens to catch.
        let rejectedKinds = ClipContentKind.textEditingRejectedKinds.map(\.rawValue)
        let kindPlaceholders = rejectedKinds.map { _ in "?" }.joined(separator: ", ")
        try await writer.write { db in
            var arguments: [any DatabaseValueConvertible] = [
                text, String(text.prefix(120)), Date(), id.uuidString
            ]
            arguments.append(contentsOf: rejectedKinds)
            arguments.append("public.file-url")
            try db.execute(
                sql: """
                    UPDATE clip
                    SET contentText = ?, preview = ?, updatedAt = ?, needsUpload = \(UploadMark.queued), parts = NULL
                    WHERE id = ?
                      AND isSensitive = 0
                      AND kind NOT IN (\(kindPlaceholders))
                      AND contentText IS NOT NULL
                      AND contentBlobHash IS NULL
                      AND (contentTypeIdentifier IS NULL OR contentTypeIdentifier != ?)
                    """,
                arguments: StatementArguments(arguments))
            guard db.changesCount == 1 else { throw ClipTextEditError.readOnly }
            try db.execute(
                sql: "DELETE FROM clip_embedding WHERE clipID = ?",
                arguments: [id.uuidString])
        }
    }

    /// Creates a snippet from scratch (the `gancho save` / editor-import path),
    /// bypassing the capture pipeline. Lands directly in the curated world
    /// (`isSnippet`), exempt from retention. The source language is recorded
    /// as a `lang:<id>` tag (no schema/sync change) so the Library can show
    /// and search by it. No dedupe: an explicit save is always intentional.
    @discardableResult
    public func saveSnippet(
        title: String, text: String, language: String? = nil
    ) async throws
        -> ClipItem
    {
        let trimmedLanguage = language?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tags = (trimmedLanguage?.isEmpty == false) ? ["lang:\(trimmedLanguage!)"] : []
        // Every save is stored as code, so only a language tells code from prose with fields.
        let isLiteral = SnippetTemplate.shouldDefaultToLiteral(
            kind: tags.isEmpty ? .text : .code, text: text)
        let item = ClipItem(
            kind: .code, title: title, preview: String(text.prefix(120)),
            contentHash: ClipItem.hash(of: text, kind: .code), tags: tags,
            isLiteralText: isLiteral)
        var row = ClipRow(item: item)
        row.contentText = text
        row.isSnippet = true
        let finalRow = row
        try await writer.write { db in try finalRow.insert(db) }
        return item
    }

    /// Edits a snippet's title and full text content (the editor surface),
    /// with the same sync and semantic bookkeeping as a draft save. Missing and
    /// demoted rows remain no-ops.
    public func updateSnippet(id: UUID, title: String, text: String) async throws {
        try await writer.write { db in
            guard let row = try ClipRow.fetchOne(db, key: id.uuidString), row.isSnippet else {
                return
            }
            try Self.writeSnippetEdit(
                row,
                edit: SnippetEdit(
                    title: title, text: text, keyword: row.keyword,
                    isLiteralText: row.isLiteralText ?? false),
                now: .now, in: db)
        }
    }

    struct SnippetEdit {
        let title: String
        let text: String
        let keyword: String?
        let isLiteralText: Bool
    }

    /// The bookkeeping every snippet edit shares, run inside the caller's write
    /// transaction. Only a changed title or body advances `updatedAt` (the
    /// shared conflict timestamp and part of `contextRevision`) and queues an
    /// upload; an unchanged save never clears an already-pending one. Only a
    /// changed body discards the stale semantic vector.
    /// A cleared keyword leaves an empty one behind, see `ClipRow.keyword`.
    static func writeSnippetEdit(
        _ row: ClipRow, edit: SnippetEdit, now: Date, in db: Database
    ) throws {
        let sharedFieldsChanged = row.title != edit.title || row.contentText != edit.text
        try db.execute(
            sql: """
                UPDATE clip SET title = ?, contentText = ?, preview = ?,
                    keyword = \(keywordOrCleared),
                    isLiteralText = ?,
                    updatedAt = CASE WHEN ? THEN ? ELSE updatedAt END,
                    needsUpload = CASE WHEN \(ClipSafePresentation.isUnprotectedSQL()) THEN (CASE WHEN ? THEN \(UploadMark.queued) ELSE needsUpload END) ELSE 0 END
                WHERE id = ? AND isSnippet = 1
                """,
            arguments: [
                edit.title, edit.text, String(edit.text.prefix(120)), edit.keyword,
                edit.isLiteralText, sharedFieldsChanged, now, sharedFieldsChanged, row.id
            ])
        if row.contentText != edit.text {
            try db.execute(sql: "DELETE FROM clip_embedding WHERE clipID = ?", arguments: [row.id])
        }
    }

    private static let keywordOrCleared =
        "COALESCE(?, CASE WHEN keyword IS NOT NULL THEN '' END)"

    /// Sets (or clears, with nil/blank) a snippet's invocation keyword.
    public func setKeyword(id: UUID, keyword: String?) async throws {
        let trimmed = keyword?.trimmingCharacters(in: .whitespacesAndNewlines)
        try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE clip SET keyword = \(Self.keywordOrCleared), updatedAt = ?
                    WHERE id = ? AND isSnippet = 1
                    """,
                arguments: [(trimmed?.isEmpty == false) ? trimmed : nil, Date(), id.uuidString])
        }
    }

    /// Bumps the usage counter — call when a snippet is inserted.
    public func incrementUses(id: UUID) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE clip SET uses = uses + 1 WHERE id = ?", arguments: [id.uuidString])
        }
    }

    /// Records a paste/copy of any clip: bumps `uses` and freshens `lastUsedAt`
    /// (what the frecency re-rank reads; `idx_clip_frecency` covers the pair).
    /// Deliberately does NOT set `needsUpload` — one sync cycle per paste would
    /// be a storm; the freshened `lastUsedAt` rides along with the clip's next
    /// real change instead (accepted, documented drift).
    public func recordUse(id: UUID, now: Date = .now) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE clip SET uses = uses + 1, lastUsedAt = ? WHERE id = ?",
                arguments: [now, id.uuidString])
        }
    }

    /// Stamps only the local paste time, for text pasted from a clip's transform
    /// or OCR result: no use, no last use, no snippet suggestion.
    public func recordDerivedPaste(id: UUID, now: Date = .now) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE clip SET lastPastedAt = ? WHERE id = ?",
                arguments: [now, id.uuidString])
        }
    }

    /// Records one successful reuse and resolves a one-shot promotion candidate
    /// in the same write transaction. Only a paste stamps `lastPastedAt`. The
    /// query returns metadata only; content is neither loaded nor logged. Exact
    /// equality makes the nudge one-shot: the next use advances past the threshold. A dismissed clip counts from
    /// its uses when dismissed, and a clip turned down for good never returns.
    @discardableResult
    public func recordUseAndSnippetSuggestion(
        id: UUID, now: Date = .now,
        requiredUses: Int = SnippetLimits.promotionSuggestionUseThreshold,
        isPaste: Bool
    ) async throws -> ClipItem? {
        // The candidate rule never nudges the user to permanently retain and
        // sync a masked-preview kind (secret/card/JWT): promotion would outlive
        // the short sensitive lifetime and cross devices.
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE clip SET uses = uses + 1, lastUsedAt = ? WHERE id = ?",
                arguments: [now, id.uuidString])
            if isPaste {
                try db.execute(
                    sql: "UPDATE clip SET lastPastedAt = ? WHERE id = ?",
                    arguments: [now, id.uuidString])
            }
            return try ClipRow.filter(
                sql: "id = ? AND " + Self.snippetCandidateSQL(usesComparison: "="),
                arguments: [id.uuidString, requiredUses]
            ).fetchOne(db)?.item
        }
    }

    /// The text, and any merged parts, of the clip `offset` places back in history, for a clipboard
    /// placeholder. Pins sit at their own time and snippets don't count. Nil
    /// past the end, for non-text clips, and for anything shown masked.
    public func historyTextForSnippet(
        offset: Int, now: Date = .now
    ) async throws -> (text: String, parts: ClipParts?)? {
        guard offset >= 0 else { return nil }
        let item = try await writer.read { db in
            try ClipRow
                .select(ClipRow.metadataColumns)
                .filter(Column("isArchived") == false && Column("isSnippet") == false)
                .filter(sql: Self.unexpiredPredicate, arguments: [now])
                .order(sql: "COALESCE(lastUsedAt, createdAt) DESC")
                .limit(1, offset: offset)
                .fetchOne(db)?
                .item
        }
        guard let item, !ClipSafePresentation.requiresMasking(item),
            case .text(let text)? = try await content(for: item.id)
        else { return nil }
        return (text, item.parts)
    }

    /// The snippet invoked by an exact keyword (case-insensitive), if any — the
    /// in-app keyword expansion path.
    public func snippet(matchingKeyword keyword: String) async throws -> ClipItem? {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return try await writer.read { db in
            try ClipRow.filter(
                sql: "isSnippet = 1 AND keyword = ? COLLATE NOCASE", arguments: [trimmed]
            ).fetchOne(db)?.item
        }
    }
}

private enum ClipTextEditError: Error {
    case readOnly
}
