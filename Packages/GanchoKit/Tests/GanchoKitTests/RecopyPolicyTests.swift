import Foundation
import Testing

@testable import GanchoKit

@Suite("Recopy dates")
struct RecopyPolicyTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func resolve(
        created: TimeInterval = -3_600, expires: TimeInterval? = nil, sensitive: Bool = false,
        incomingCreated: TimeInterval = 0, incomingExpires: TimeInterval? = nil
    ) -> RecopyPolicy {
        RecopyPolicy.resolve(
            existingCreatedAt: now.addingTimeInterval(created),
            existingExpiresAt: expires.map { now.addingTimeInterval($0) },
            isSensitive: sensitive,
            incomingCreatedAt: now.addingTimeInterval(incomingCreated),
            incomingExpiresAt: incomingExpires.map { now.addingTimeInterval($0) }, now: now)
    }

    @Test("A live sensitive clip advances createdAt but never extends its expiry")
    func liveSensitiveKeepsExpiry() {
        let result = resolve(expires: 120, sensitive: true, incomingExpires: 7_200)
        #expect(result.createdAt == now)
        #expect(result.expiresAt == now.addingTimeInterval(120))
    }

    @Test("An older or future-dated duplicate never moves createdAt backwards or past now")
    func createdAtIsBounded() {
        #expect(resolve(incomingCreated: -7_200).createdAt == now.addingTimeInterval(-3_600))
        #expect(resolve(incomingCreated: 3_600).createdAt == now)
    }

    @Test("An expired row takes the new copy's expiry; an expired secret without one stays expired")
    func expiredRows() {
        let revived = resolve(expires: -60, incomingExpires: 600)
        #expect(revived.expiresAt == now.addingTimeInterval(600))
        #expect(revived.createdAt == now)
        let secret = resolve(expires: -60, sensitive: true)
        #expect(secret.expiresAt == now.addingTimeInterval(-60))
        #expect(secret.createdAt == now.addingTimeInterval(-3_600))
    }

    @Test(
        "Recopying an un-expiring protected row adopts the incoming expiry without extending a live one"
    )
    func protectedRowAdoptsMissingExpiry() {
        let legacyJWT = RecopyPolicy.resolve(
            existingCreatedAt: now.addingTimeInterval(-3_600), existingExpiresAt: nil,
            isSensitive: false, requiresMasking: true,
            incomingCreatedAt: now, incomingExpiresAt: now.addingTimeInterval(1_800), now: now)
        #expect(legacyJWT.expiresAt == now.addingTimeInterval(1_800))

        let liveJWT = RecopyPolicy.resolve(
            existingCreatedAt: now.addingTimeInterval(-60),
            existingExpiresAt: now.addingTimeInterval(600),
            isSensitive: false, requiresMasking: true,
            incomingCreatedAt: now, incomingExpiresAt: now.addingTimeInterval(1_800), now: now)
        #expect(liveJWT.expiresAt == now.addingTimeInterval(600))

        let expiredJWT = RecopyPolicy.resolve(
            existingCreatedAt: now.addingTimeInterval(-3_600),
            existingExpiresAt: now.addingTimeInterval(-60),
            isSensitive: false, requiresMasking: true,
            incomingCreatedAt: now, incomingExpiresAt: now.addingTimeInterval(1_800), now: now)
        #expect(expiredJWT.expiresAt == now.addingTimeInterval(1_800))

        let expiredJWTWithoutNewExpiry = RecopyPolicy.resolve(
            existingCreatedAt: now.addingTimeInterval(-3_600),
            existingExpiresAt: now.addingTimeInterval(-60),
            isSensitive: false, requiresMasking: true,
            incomingCreatedAt: now, incomingExpiresAt: nil, now: now)
        #expect(expiredJWTWithoutNewExpiry.expiresAt == now.addingTimeInterval(-60))
        #expect(expiredJWTWithoutNewExpiry.createdAt == now.addingTimeInterval(-3_600))

        let plain = RecopyPolicy.resolve(
            existingCreatedAt: now.addingTimeInterval(-3_600), existingExpiresAt: nil,
            isSensitive: false, requiresMasking: false,
            incomingCreatedAt: now, incomingExpiresAt: now.addingTimeInterval(1_800), now: now)
        #expect(plain.expiresAt == nil)
    }
}
