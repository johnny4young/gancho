import Foundation

/// When each copy was first seen past its 30 days. A clock set forward makes
/// every copy look old at once, so one look is never enough to delete.
struct ArchivedCopyExpiryWait: Codable, Equatable {
    static let filename = ".archived-copy-expiry.json"
    static let interval: TimeInterval = 86_400

    private(set) var firstSeen: [String: Date] = [:]

    init() {}

    /// A missing or damaged file starts every wait again.
    init(in directory: URL) {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(Self.filename)),
            let stored = try? JSONDecoder().decode(Self.self, from: data)
        else { return }
        self = stored
    }

    /// Keeps the waits of `expired` alone. A copy that no longer looks expired, or
    /// that was first seen later than `now`, starts again: the clock was wrong.
    func updated(for expired: some Sequence<String>, now: Date) -> Self {
        var updated = Self()
        for name in expired {
            updated.firstSeen[name] = firstSeen[name].flatMap { $0 <= now ? $0 : nil } ?? now
        }
        return updated
    }

    func isOver(for name: String, now: Date) -> Bool {
        firstSeen[name].map { now.timeIntervalSince($0) >= Self.interval } ?? false
    }

    /// The date to show for a copy that expires on `expiry`.
    func removalDate(of name: String, expiry: Date) -> Date {
        firstSeen[name].map { max(expiry, $0.addingTimeInterval(Self.interval)) } ?? expiry
    }

    func save(in directory: URL) throws {
        try ArchivedStoreRecovery.writeJournalAtomically(
            self, named: Self.filename, in: directory)
    }
}
