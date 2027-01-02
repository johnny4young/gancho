import Foundation

/// The dates a deduplicated clip takes when the same content is copied again.
struct RecopyPolicy: Equatable {
    var createdAt: Date
    var expiresAt: Date?

    /// A recopy is a new capture: `createdAt` advances (never past `now`, so a
    /// skewed clock cannot pin a clip on top) and an expired row takes the new
    /// copy's expiry. A protected row without an expiry adopts the new one, and
    /// an expired one stays expired when the copy brings none. A live expiry is
    /// extended only for a JWT not flagged sensitive, which keeps the later date.
    static func resolve(
        existing: ClipItem, incomingCreatedAt: Date, incomingExpiresAt: Date?, now: Date
    ) -> RecopyPolicy {
        let isExpired = existing.expiresAt.map { $0 <= now } ?? false
        let isProtected = ClipSafePresentation.requiresMasking(existing)
        if isExpired, isProtected, incomingExpiresAt == nil {
            return RecopyPolicy(createdAt: existing.createdAt, expiresAt: existing.expiresAt)
        }
        var expiresAt = existing.expiresAt
        if isExpired || (isProtected && expiresAt == nil) {
            expiresAt = incomingExpiresAt
        } else if BareJWTLifetime.applies(to: existing), let current = expiresAt {
            expiresAt = max(current, incomingExpiresAt ?? current)
        }
        return RecopyPolicy(
            createdAt: max(existing.createdAt, min(incomingCreatedAt, now)), expiresAt: expiresAt)
    }

    /// Whether a delete that began at `cutoff` must leave the row alone. Only a
    /// recopy, from any process, advances both dates: using a clip leaves
    /// `createdAt`, and marking it as a secret leaves `lastUsedAt`.
    static func isSavedAgain(_ item: ClipItem?, after cutoff: Date?) -> Bool {
        guard let item, let cutoff, let lastUsedAt = item.lastUsedAt else { return false }
        return item.createdAt > cutoff && lastUsedAt > cutoff
    }
}
