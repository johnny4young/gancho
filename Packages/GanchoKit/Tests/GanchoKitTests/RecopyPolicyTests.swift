import Foundation
import Testing

@testable import GanchoKit

@Suite("Recopy dates")
struct RecopyPolicyTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func resolve(
        created: TimeInterval = -3_600, expires: TimeInterval? = nil, sensitive: Bool = false,
        kind: ClipContentKind = .text, incomingCreated: TimeInterval = 0,
        incomingExpires: TimeInterval? = nil
    ) -> RecopyPolicy {
        RecopyPolicy.resolve(
            existing: ClipItem(
                createdAt: now.addingTimeInterval(created), kind: kind, preview: "",
                isSensitive: sensitive, expiresAt: expires.map { now.addingTimeInterval($0) }),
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

    struct JWTRecopy {
        var sensitive = false
        let existing: TimeInterval?
        let incoming: TimeInterval?
        let expected: TimeInterval?
    }

    @Test(
        "A JWT keeps the later expiry, a flagged one never extends, a copy without one changes nothing",
        arguments: [
            JWTRecopy(existing: 60, incoming: 1_800, expected: 1_800),
            JWTRecopy(existing: 1_800, incoming: 60, expected: 1_800),
            JWTRecopy(existing: 60, incoming: nil, expected: 60),
            JWTRecopy(existing: -60, incoming: nil, expected: -60),
            JWTRecopy(existing: nil, incoming: nil, expected: nil),
            JWTRecopy(existing: nil, incoming: 1_800, expected: 1_800),
            JWTRecopy(sensitive: true, existing: 60, incoming: 1_800, expected: 60),
            JWTRecopy(sensitive: true, existing: nil, incoming: 1_800, expected: 1_800)
        ])
    func recopiedJWT(_ copy: JWTRecopy) {
        let result = resolve(
            expires: copy.existing, sensitive: copy.sensitive, kind: .jwt,
            incomingExpires: copy.incoming)
        #expect(result.expiresAt == copy.expected.map { now.addingTimeInterval($0) })
    }

    @Test("Plain text without an expiry takes none from a recopy")
    func plainTextStaysUnexpiring() {
        #expect(resolve(incomingExpires: 1_800).expiresAt == nil)
    }
}
