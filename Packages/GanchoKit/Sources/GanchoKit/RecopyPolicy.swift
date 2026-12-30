import Foundation

/// The dates a deduplicated clip takes when the same content is copied again.
struct RecopyPolicy: Equatable {
    var createdAt: Date
    var expiresAt: Date?

    /// A recopy is a new capture: `createdAt` advances (never past `now`, so a
    /// skewed clock cannot pin a clip on top) and an expired row takes the new
    /// copy's expiry. A live expiry is never extended, an expired protected row
    /// without a new expiry stays expired, and an un-expiring protected row
    /// adopts an incoming expiry when recopied.
    static func resolve(
        existingCreatedAt: Date, existingExpiresAt: Date?, isProtected: Bool,
        incomingCreatedAt: Date, incomingExpiresAt: Date?, now: Date
    ) -> RecopyPolicy {
        let isExpired = existingExpiresAt.map { $0 <= now } ?? false
        if isExpired, isProtected, incomingExpiresAt == nil {
            return RecopyPolicy(createdAt: existingCreatedAt, expiresAt: existingExpiresAt)
        }
        let takesNewExpiry = isExpired || (isProtected && existingExpiresAt == nil)
        return RecopyPolicy(
            createdAt: max(existingCreatedAt, min(incomingCreatedAt, now)),
            expiresAt: takesNewExpiry ? incomingExpiresAt : existingExpiresAt)
    }
}
