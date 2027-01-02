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
    /// Off because Gancho's data was deleted in iCloud settings. This device is
    /// asked again before it uploads anything.
    case pausedAfterPurge

    public static let storageKey = "icloud-sync-opt-in"
    private static let purgeKey = "icloud-sync-stopped-by-purge"

    public var allowsSync: Bool { self == .enabled || self == .alreadySyncing }

    /// Whether the app still owes this device the question.
    public var needsAnswer: Bool {
        self == .notAsked || self == .alreadySyncing || self == .pausedAfterPurge
    }

    /// `syncStateURL` is where the engine keeps its checkpoint: a file there
    /// means this device synced before the question existed.
    public static func load(from defaults: UserDefaults, syncStateURL: URL) -> Self {
        if let rawValue = defaults.string(forKey: storageKey),
            let stored = Self(rawValue: rawValue)
        {
            return stored == .disabled && defaults.bool(forKey: purgeKey)
                ? .pausedAfterPurge : stored
        }
        let hasSynced = [syncStateURL, SyncStateStore.pollURL(for: syncStateURL)]
            .contains { FileManager.default.fileExists(atPath: $0.path) }
        guard hasSynced else { return .notAsked }
        // Written down now, because a sync reset deletes the files read above.
        Self.alreadySyncing.save(to: defaults)
        return .alreadySyncing
    }

    /// A purge is stored as `disabled` plus its reason: an older version would
    /// read an unknown value as a device that is still syncing.
    public func save(to defaults: UserDefaults) {
        let purged = self == .pausedAfterPurge
        defaults.set((purged ? .disabled : self).rawValue, forKey: Self.storageKey)
        defaults.set(purged, forKey: Self.purgeKey)
    }
}
