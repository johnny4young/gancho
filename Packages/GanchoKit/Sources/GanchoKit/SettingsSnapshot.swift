import Foundation

/// Portable settings document: everything
/// a reinstall needs, versioned, content-free by construction — preferences
/// only, never clips.
public struct SettingsSnapshot: Sendable, Equatable, Codable {
    public static let currentVersion = 1

    public var version: Int
    public var retention: RetentionPolicy
    /// True when the global window is the untouched fresh-install default, not a
    /// choice. Omitted otherwise, as in files from older versions.
    public var retentionIsDefault: Bool?
    /// App-level extras (panel position, dock visibility…) as a flat string
    /// map so platform shells can round-trip their own keys without schema
    /// churn here.
    public var appSettings: [String: String]
    /// Capture preferences serialize through their own Codable.
    public var capturePreferencesJSON: Data

    public init(
        version: Int = SettingsSnapshot.currentVersion,
        retention: RetentionPolicy,
        retentionIsDefault: Bool = false,
        capturePreferencesJSON: Data,
        appSettings: [String: String] = [:]
    ) {
        self.version = version
        self.retention = retention
        self.retentionIsDefault = retentionIsDefault ? true : nil
        // Older versions ignore the flag and apply `global`, so it carries the
        // 1 year they expect instead of a window that would delete history.
        if retentionIsDefault { self.retention.global = .year }
        self.capturePreferencesJSON = capturePreferencesJSON
        self.appSettings = appSettings
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    /// Saves the imported policy and returns it. An untouched default is not a
    /// choice, so this device keeps its own global window: shrinking it would
    /// delete older history, on every device when sync is on.
    public func applyRetention(to defaults: UserDefaults) -> RetentionPolicy {
        var policy = retention
        var staysAutoAssigned = false
        if retentionIsDefault == true {
            policy.global = RetentionPolicy.load(from: defaults).global
            staysAutoAssigned = RetentionPolicy.isAutoAssignedDefault(in: defaults)
        }
        policy.save(to: defaults, autoAssigned: staysAutoAssigned)
        return policy
    }

    public static func decode(_ data: Data) throws -> SettingsSnapshot {
        let snapshot = try JSONDecoder().decode(SettingsSnapshot.self, from: data)
        guard snapshot.version == currentVersion else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: [],
                    debugDescription: "Unsupported settings snapshot version \(snapshot.version)"))
        }
        return snapshot
    }
}
