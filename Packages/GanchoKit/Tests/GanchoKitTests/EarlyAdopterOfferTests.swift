import Foundation
import Testing

@testable import GanchoKit

@Suite("Early Adopter offer window")
struct EarlyAdopterOfferTests {
    private func utc(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    @Test("The offer is active through the last second of March 15, 2027 UTC")
    func activeThroughLastDay() {
        #expect(EarlyAdopterOffer.isActive(now: utc("2026-12-14T00:00:00Z")))
        #expect(EarlyAdopterOffer.isActive(now: utc("2027-03-15T23:59:59Z")))
    }

    @Test("The offer is over from March 16, 2027 UTC")
    func overAfterLastDay() {
        #expect(!EarlyAdopterOffer.isActive(now: utc("2027-03-16T00:00:00Z")))
        #expect(!EarlyAdopterOffer.isActive(now: utc("2028-01-01T00:00:00Z")))
    }
}
