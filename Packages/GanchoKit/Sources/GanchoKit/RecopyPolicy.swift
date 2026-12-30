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
        existingCreatedAt: Date, existingExpiresAt: Date?, isSensitive: Bool,
        requiresMasking: Bool = false,
        incomingCreatedAt: Date, incomingExpiresAt: Date?, now: Date
    ) -> RecopyPolicy {
        let isExpired = existingExpiresAt.map { $0 <= now } ?? false
        if isExpired, isSensitive || requiresMasking, incomingExpiresAt == nil {
            return RecopyPolicy(createdAt: existingCreatedAt, expiresAt: existingExpiresAt)
        }
        let resolvedExpiry: Date?
        if isExpired {
            resolvedExpiry = incomingExpiresAt
        } else if existingExpiresAt == nil, requiresMasking || isSensitive {
            resolvedExpiry = incomingExpiresAt
        } else {
            resolvedExpiry = existingExpiresAt
        }
        return RecopyPolicy(
            createdAt: max(existingCreatedAt, min(incomingCreatedAt, now)),
            expiresAt: resolvedExpiry)
    }
}
