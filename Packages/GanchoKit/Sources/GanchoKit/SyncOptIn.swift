import Foundation

/// This device's answer to "sync my history with iCloud?". Pro only makes sync
/// available; this is what starts it. Kept per device: it is never synced and
/// never part of an exported settings snapshot.
public enum SyncOptIn: String, Sendable, Equatable, CaseIterable {
    /// Not answered yet, so nothing uploads.
    case notAsked
    /// Not answered yet, on a device that was already syncing before the
    /// question existed. It keeps syncing until the person decides.
    case alreadySyncing
    case enabled
    case disabled
    /// CloudKit purged Gancho's zone; stays off until resumed explicitly.
    case pausedAfterPurge

    public static let storageKey = "icloud-sync-opt-in"

    public var allowsSync: Bool { self == .enabled || self == .alreadySyncing }

    /// Whether the app still owes this device the question.
    public var needsAnswer: Bool { self == .notAsked || self == .alreadySyncing }

    /// `syncStateURL` is where the engine keeps its checkpoint: a file there
    /// means this device synced before the question existed.
    public static func load(from defaults: UserDefaults, syncStateURL: URL) -> Self {
        if let rawValue = defaults.string(forKey: storageKey),
            let stored = Self(rawValue: rawValue)
        {
            return stored
        }
        let hasSynced = [syncStateURL, SyncStateStore.pollURL(for: syncStateURL)]
            .contains { FileManager.default.fileExists(atPath: $0.path) }
        guard hasSynced else { return .notAsked }
        // Written down now, because a sync reset deletes the files read above.
        Self.alreadySyncing.save(to: defaults)
        return .alreadySyncing
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(rawValue, forKey: Self.storageKey)
    }
}
