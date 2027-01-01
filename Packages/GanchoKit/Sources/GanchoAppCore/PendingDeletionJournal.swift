import Foundation

/// Keeps the ids of deletes still inside their undo window, and when each began,
/// so the next launch can finish them. Ids and dates only, never clip content.
public struct PendingDeletionJournal {
    private static let key = "pending-deletions"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) { self.defaults = defaults }

    func save(_ cutoffs: [UUID: Date]) {
        guard !cutoffs.isEmpty else { return defaults.removeObject(forKey: Self.key) }
        defaults.set(
            Dictionary(uniqueKeysWithValues: cutoffs.map { ($0.key.uuidString, $0.value) }),
            forKey: Self.key)
    }

    func load() -> [UUID: Date] {
        let stored = defaults.dictionary(forKey: Self.key) ?? [:]
        return Dictionary(
            uniqueKeysWithValues: stored.compactMap { key, value in
                guard let id = UUID(uuidString: key), let date = value as? Date else { return nil }
                return (id, date)
            })
    }
}
