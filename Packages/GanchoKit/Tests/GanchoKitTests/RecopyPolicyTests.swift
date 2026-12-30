import Foundation
import Testing

@testable import GanchoKit

@Suite("Recopy dates")
struct RecopyPolicyTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func resolve(
        created: TimeInterval = -3_600, expires: TimeInterval? = nil, protected: Bool = false,
        incomingCreated: TimeInterval = 0, incomingExpires: TimeInterval? = nil
    ) -> RecopyPolicy {
        RecopyPolicy.resolve(
            existingCreatedAt: now.addingTimeInterval(created),
            existingExpiresAt: expires.map { now.addingTimeInterval($0) },
            isProtected: protected,
            incomingCreatedAt: now.addingTimeInterval(incomingCreated),
            incomingExpiresAt: incomingExpires.map { now.addingTimeInterval($0) }, now: now)
    }

    @Test("A live sensitive clip advances createdAt but never extends its expiry")
    func liveSensitiveKeepsExpiry() {
        let result = resolve(expires: 120, protected: true, incomingExpires: 7_200)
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
        let secret = resolve(expires: -60, protected: true)
        #expect(secret.expiresAt == now.addingTimeInterval(-60))
        #expect(secret.createdAt == now.addingTimeInterval(-3_600))
    }

    @Test("Only a protected row without an expiry takes one from a recopy")
    func protectedRowAdoptsMissingExpiry() {
        let kept = resolve(protected: true, incomingExpires: 1_800)
        #expect(kept.expiresAt == now.addingTimeInterval(1_800))
        #expect(resolve(incomingExpires: 1_800).expiresAt == nil)
    }
}
