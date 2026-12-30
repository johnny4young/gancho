import Foundation
import GRDB

/// How long a JWT that is not flagged sensitive stays in history. The date
/// only bites while nothing keeps the clip: a pin, a board or a snippet.
public enum BareJWTLifetime {
    public static let duration: TimeInterval = 1_800

    static func applies(to item: ClipItem) -> Bool {
        item.kind == .jwt && !item.isSensitive
    }

    private static let isKeptSQL =
        "(clip.isPinned = 1 OR clip.isSnippet = 1 OR clip.id IN (SELECT clipID FROM clip_board))"

    /// Runs `change`, then restarts the lifetime of each JWT matching
    /// `predicate` that it left with nothing keeping it. Every write that can
    /// remove a pin, a board or a snippet goes through here, so a clip kept
    /// past its date never vanishes when it is let go.
    static func restartingWhenLetGo(
        where predicate: String, arguments: StatementArguments, now: Date, in db: Database,
        _ change: () throws -> Void
    ) throws {
        let kept = try String.fetchAll(
            db,
            sql: "SELECT id FROM clip WHERE kind = '\(ClipContentKind.jwt.rawValue)' "
                + "AND isSensitive = 0 AND \(isKeptSQL) AND \(predicate)",
            arguments: arguments)
        try change()
        for id in kept {
            try db.execute(
                sql: "UPDATE clip SET expiresAt = ? WHERE id = ? AND NOT \(isKeptSQL)",
                arguments: [now.addingTimeInterval(duration), id])
        }
    }
}
