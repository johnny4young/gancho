import Foundation

/// How long each copy has been seen past its 30 days. A clock set forward makes
/// every copy look old at once, so a copy is deleted only after a day of passes,
/// where the time between two of them counts for an hour at most.
struct ArchivedCopyExpiryWait: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var observed: TimeInterval
        var lastSeen: Date
    }

    static let filename = ".archived-copy-expiry.json"
    static let required: TimeInterval = 86_400
    static let longestGap: TimeInterval = 3600

    var entries: [String: Entry] = [:]

    init() {}

    /// A missing or damaged file starts every wait again.
    init(in directory: URL) {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(Self.filename)),
            let stored = try? JSONDecoder().decode(Self.self, from: data)
        else { return }
        self = stored
    }

    /// Keeps the waits of `expired` alone. A copy that no longer looks expired, or
    /// that was last seen later than `now`, starts again: the clock was wrong.
    func updated(for expired: some Sequence<String>, now: Date) -> Self {
        var updated = Self()
        for name in expired {
            var entry = Entry(observed: 0, lastSeen: now)
            if let last = entries[name], last.lastSeen <= now, last.observed >= 0 {
                let gap = min(now.timeIntervalSince(last.lastSeen), Self.longestGap)
                entry.observed = last.observed + gap
            }
            updated.entries[name] = entry
        }
        return updated
    }

    /// Whether a pass can leave these copies alone: it would add little to the wait.
    func isRecent(for names: some Sequence<String>, now: Date) -> Bool {
        names.allSatisfy { name in
            guard let last = entries[name]?.lastSeen else { return false }
            return last <= now && now.timeIntervalSince(last) < Self.longestGap
        }
    }

    func isOver(for name: String) -> Bool {
        (entries[name]?.observed ?? 0) >= Self.required
    }

    /// The earliest date a copy that expires on `expiry` can go.
    func removalDate(of name: String, expiry: Date) -> Date {
        guard let entry = entries[name] else { return expiry }
        return max(expiry, entry.lastSeen.addingTimeInterval(Self.required - entry.observed))
    }

    func save(in directory: URL) throws {
        try ArchivedStoreRecovery.writeJournalAtomically(
            self, named: Self.filename, in: directory)
    }
}
