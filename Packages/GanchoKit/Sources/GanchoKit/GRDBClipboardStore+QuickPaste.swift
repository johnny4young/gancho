import Foundation
import GRDB

extension GRDBClipboardStore {
    /// Most recent active clips ordered purely by capture or last-paste time
    /// (without floating pins), backing the compact Quick Paste mini-list.
    public func recentForQuickPaste(
        limit: Int, orderByLastUsed: Bool
    ) async throws -> [ClipItem] {
        guard limit > 0 else { return [] }
        let now = Date.now
        return try await writer.read { db in
            let request =
                orderByLastUsed
                ? Self.quickPasteByPaste(now: now)
                : Self.quickPasteByCapture(now: now)
            return try request.limit(limit).fetchAll(db).map(\.item)
        }
    }

    static func quickPasteByCapture(now: Date) -> QueryInterfaceRequest<ClipRow> {
        ClipRow
            .select(ClipRow.metadataColumns)
            .filter(Column("isArchived") == false)
            .filter(sql: Self.unexpiredPredicate, arguments: [now])
            .order(Column("createdAt").desc)
    }

    static func quickPasteByPaste(now: Date) -> QueryInterfaceRequest<ClipRow> {
        ClipRow
            .select(ClipRow.metadataColumns)
            .filter(Column("isArchived") == false)
            .filter(sql: Self.unexpiredPredicate, arguments: [now])
            .order(SQL(sql: Self.pasteOrCaptureSQL).sqlExpression.desc)
    }
}
