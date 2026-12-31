import Foundation

/// Erases what versions up to 0.15 left on this device for optional diagnostics:
/// Gancho's own keys, plus the TelemetryDeck SDK's defaults suite and unsent signals.
public enum LegacyAnalyticsCleanup {
    private static let appID = "47011A23-EF67-4337-BDC5-09A4121AE820"
    /// The SDK names its suite after the last 12 hex digits of the app ID's SHA-256.
    static let sdkSuite = "com.telemetrydeck.055cef3030b6"
    static let signalsDoneKey = "legacy-signal-cache-cleaned"
    static let signalsAttemptsKey = "legacy-signal-cache-attempts"
    static let maxFileBytes = 16 * 1024 * 1024
    static let maxAttempts = 3

    private enum RemoveOutcome {
        case done
        case concurrentChange
        case retryableFailure
    }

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
        at url: URL, defaults: UserDefaults, maxBytes: Int = maxFileBytes,
        beforeWrite: () -> Void = {}
    ) {
        guard !defaults.bool(forKey: signalsDoneKey) else { return }
        do {
            switch try removeSignals(at: url, maxBytes: maxBytes, beforeWrite: beforeWrite) {
            case .done:
                markDone(in: defaults)
            case .concurrentChange:
                break
            case .retryableFailure:
                recordFailure(in: defaults)
            }
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
            if (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil {
                recordFailure(in: defaults)
            } else {
                markDone(in: defaults)
            }
        } catch {
            recordFailure(in: defaults)
        }
    }

    private static func markDone(in defaults: UserDefaults) {
        defaults.set(true, forKey: signalsDoneKey)
        defaults.removeObject(forKey: signalsAttemptsKey)
    }

    private static func recordFailure(in defaults: UserDefaults) {
        let prior = max(0, defaults.integer(forKey: signalsAttemptsKey))
        if prior >= maxAttempts - 1 {
            markDone(in: defaults)
        } else {
            defaults.set(prior + 1, forKey: signalsAttemptsKey)
        }
    }

    private static func fileSize(at url: URL) -> Int? {
        var resolved = url.resolvingSymlinksInPath()
        resolved.removeCachedResourceValue(forKey: .fileSizeKey)
        return (try? resolved.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
    }

    /// Reads at most `maxBytes`, returning `nil` if the file exceeds the ceiling.
    private static func readBounded(at url: URL, maxBytes: Int) throws -> Data? {
        guard maxBytes >= 0 else { return nil }
        if let size = fileSize(at: url), size > maxBytes { return nil }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var buffer = Data()
        while true {
            let remaining = maxBytes - buffer.count
            let chunkSize = remaining > 0 ? min(64 << 10, remaining) : 1
            let reachedEnd = try autoreleasepool { () throws -> Bool in
                guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                    return true
                }
                buffer.append(chunk)
                return false
            }
            if buffer.count > maxBytes { return nil }
            if reachedEnd { return buffer }
        }
    }

    /// Outside a sandbox every app using the SDK shares this file, so only
    /// Gancho's signals go. `.concurrentChange` leaves the retry budget untouched.
    private static func removeSignals(
        at url: URL, maxBytes: Int, beforeWrite: () -> Void
    ) throws -> RemoveOutcome {
        guard let data = try readBounded(at: url, maxBytes: maxBytes),
            let signals = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else {
            return .retryableFailure
        }
        let others = signals.filter { $0["appID"] as? String != appID }
        guard others.count < signals.count else { return .done }
        let originalDigest = GanchoArchive.sha256(data)
        let kept = others.isEmpty ? nil : try JSONSerialization.data(withJSONObject: others)
        beforeWrite()
        if let size = fileSize(at: url), size > maxBytes {
            return .concurrentChange
        }
        guard (try? GanchoArchive.fileDigest(url)) == originalDigest else {
            return .concurrentChange
        }
        if let kept {
            try kept.write(to: url, options: .atomic)
        } else {
            try FileManager.default.removeItem(at: url)
        }
        return .done
    }
}
