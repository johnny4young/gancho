import Foundation

/// Erases what versions up to 0.15 left on this device for optional diagnostics:
/// Gancho's own keys, plus the TelemetryDeck SDK's defaults suite and unsent signals.
public enum LegacyAnalyticsCleanup {
    private static let appID = "47011A23-EF67-4337-BDC5-09A4121AE820"
    /// The SDK names its suite after the last 12 hex digits of the app ID's SHA-256.
    static let sdkSuite = "com.telemetrydeck.055cef3030b6"

    static let keys =
        ["telemetry-consent", "telemetry-opted-out"]
        + [
            "started-at", "onboarding_completed", "first_capture", "first_search",
            "first_successful_reuse", "first_board_created", "first_snippet_created"
        ].map { "telemetry-activation." + $0 }
        + ["freeLimitReached", "proFeatureTouched", "settingsPro"].map { "paywall-shown-" + $0 }

    public static func run(defaults: UserDefaults) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        run(
            defaults: defaults, sdkSuite: sdkSuite,
            signalCache: caches?.appendingPathComponent("telemetrysignalcache"))
    }

    static func run(defaults: UserDefaults, sdkSuite: String, signalCache: URL?) {
        for key in keys { defaults.removeObject(forKey: key) }
        if defaults.persistentDomain(forName: sdkSuite) != nil {
            defaults.removePersistentDomain(forName: sdkSuite)
        }
        if let signalCache { removeSignals(at: signalCache) }
    }

    /// Outside a sandbox every app using the SDK shares this file, so only
    /// Gancho's signals go.
    private static func removeSignals(at url: URL) {
        guard let data = try? Data(contentsOf: url),
            let signals = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return }
        let others = signals.filter { $0["appID"] as? String != appID }
        if others.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else if others.count < signals.count,
            let kept = try? JSONSerialization.data(withJSONObject: others)
        {
            try? kept.write(to: url, options: .atomic)
        }
    }
}
