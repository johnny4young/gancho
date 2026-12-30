import Foundation
import GRDB

/// How long a JWT that is not flagged sensitive stays in history. The date
/// only bites while nothing keeps the clip: a pin, a board or a snippet. Until
/// it passes, no retention window or Free-tier limit removes or archives the clip.
public enum BareJWTLifetime {
    public static let duration: TimeInterval = 1_800

    static func applies(to item: ClipItem) -> Bool {
        applies(kind: item.kind, isSensitive: item.isSensitive)
    }

    private static func applies(kind: ClipContentKind?, isSensitive: Bool) -> Bool {
        kind == .jwt && !isSensitive
    }

    /// Whether a JWT's own date is still ahead.
    static func isRunning(
        kind: ClipContentKind?, isSensitive: Bool, expiresAt: Date?, now: Date
    ) -> Bool {
        applies(kind: kind, isSensitive: isSensitive) && expiresAt.map { $0 > now } ?? false
    }

    private static let appliesSQL =
        "clip.kind = '\(ClipContentKind.jwt.rawValue)' AND clip.isSensitive = 0"

    /// SQL counterpart of `!isRunning`. Binds `now` once.
    static let isNotRunningSQL =
        "NOT (\(appliesSQL) AND clip.expiresAt IS NOT NULL AND clip.expiresAt > ?)"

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
            sql: "SELECT id FROM clip WHERE \(appliesSQL) AND \(isKeptSQL) AND \(predicate)",
            arguments: arguments)
        try change()
        for id in kept {
            try db.execute(
                sql: "UPDATE clip SET expiresAt = ? WHERE id = ? AND NOT \(isKeptSQL)",
                arguments: [now.addingTimeInterval(duration), id])
        }
    }
}
