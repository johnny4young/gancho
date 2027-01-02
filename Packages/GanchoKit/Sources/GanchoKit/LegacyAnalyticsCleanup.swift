import Foundation

/// Erases what versions up to 0.15 left on this device for optional diagnostics:
/// Gancho's own keys, plus the TelemetryDeck SDK's defaults suite and unsent signals.
public enum LegacyAnalyticsCleanup {
    private static let appID = "47011A23-EF67-4337-BDC5-09A4121AE820"
    /// The SDK names its suite after the last 12 hex digits of the app ID's SHA-256.
    static let sdkSuite = "com.telemetrydeck.055cef3030b6"
    static let signalsDoneKey = "legacy-signal-cache-cleaned"
    static let parseFailuresKey = "legacy-signal-cache-parse-failures"

    private static let keys =
        [
            "telemetry-consent", "telemetry-opted-out", "onboarding-completed-at",
            "upgrade-started", "upgrade-completed", "dev-actions-run"
        ]
        + [
            "started-at", "onboarding_completed", "first_capture", "first_search",
            "first_successful_reuse", "first_board_created", "first_snippet_created"
        ].map { "telemetry-activation." + $0 }
        + ["freeLimitReached", "proFeatureTouched", "settingsPro"].map { "paywall-shown-" + $0 }

    public static func run(defaults: UserDefaults) {
        removePreferences(in: defaults, sdkSuite: sdkSuite)
        guard !defaults.bool(forKey: signalsDoneKey),
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else { return }
        let url = caches.appendingPathComponent("telemetrysignalcache")
        // The file can hold thousands of signals, too many to parse during launch.
        nonisolated(unsafe) let defaults = defaults
        Task.detached(priority: .utility) { cleanSignalCache(at: url, defaults: defaults) }
    }

    static func removePreferences(in defaults: UserDefaults, sdkSuite: String) {
        for key in keys { defaults.removeObject(forKey: key) }
        if defaults.persistentDomain(forName: sdkSuite) != nil {
            defaults.removePersistentDomain(forName: sdkSuite)
        }
    }

    static func cleanSignalCache(
        at url: URL, defaults: UserDefaults, beforeWrite: () -> Void = {}
    ) {
        guard !defaults.bool(forKey: signalsDoneKey) else { return }
        do {
            if try removeSignals(at: url, defaults: defaults, beforeWrite: beforeWrite) {
                defaults.set(true, forKey: signalsDoneKey)
                defaults.removeObject(forKey: parseFailuresKey)
            }
        } catch CocoaError.fileReadNoSuchFile {
            defaults.set(true, forKey: signalsDoneKey)
        } catch {
            // Not marked as done, so the next launch tries again.
        }
    }

    /// Outside a sandbox every app using the SDK shares this file, so only
    /// Gancho's signals go. False when the file has to wait for a later launch.
    private static func removeSignals(
        at url: URL, defaults: UserDefaults, beforeWrite: () -> Void
    ) throws -> Bool {
        let data = try Data(contentsOf: url)
        var others: [[String: Any]] = []
        if let signals = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            others = signals.filter { $0["appID"] as? String != appID }
            guard others.count < signals.count else { return true }
        } else {
            // No SDK can load this, but its writes aren't atomic: allow a few launches, then delete.
            let failures = defaults.integer(forKey: parseFailuresKey) + 1
            defaults.set(failures, forKey: parseFailuresKey)
            guard failures >= 3 else { return false }
        }
        let kept = others.isEmpty ? nil : try JSONSerialization.data(withJSONObject: others)
        beforeWrite()
        guard (try? Data(contentsOf: url)) == data else { return false }
        if let kept {
            try kept.write(to: url, options: .atomic)
        } else {
            try FileManager.default.removeItem(at: url)
        }
        return true
    }
}
