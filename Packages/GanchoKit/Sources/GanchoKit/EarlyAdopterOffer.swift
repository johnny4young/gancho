import Foundation

/// The direct-download Early Adopter price on Polar: $19.99 through the last
/// day below, then the regular $25. The price itself lives in Polar; this only
/// decides when the app stops advertising the offer.
public enum EarlyAdopterOffer {
    /// Last day the offer is shown, inclusive, in UTC.
    public static let lastDay = DateComponents(year: 2027, month: 3, day: 15)

    public static func isActive(now: Date = .now) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        guard let start = calendar.date(from: lastDay),
            let end = calendar.date(byAdding: .day, value: 1, to: start)
        else { return false }
        return now < end
    }
}
