import Foundation

/// Which deliveries the app already counted and announced. A process killed before
/// it removes a file replays it, and the person should not see it as news again.
public struct InboxAnnouncements {
    private static let key = "announced-inbox-deliveries"
    /// The app finishes one file at a time, so only a few can ever replay.
    static let limit = 20

    private let defaults: UserDefaults

    public init(defaults: UserDefaults) { self.defaults = defaults }

    /// True only the first time for a delivery. Saved before the caller acts on it.
    public func claim(_ id: String) -> Bool {
        let announced = defaults.stringArray(forKey: Self.key) ?? []
        guard !announced.contains(id) else { return false }
        defaults.set(Array((announced + [id]).suffix(Self.limit)), forKey: Self.key)
        return true
    }
}
