import CryptoKit
import Foundation
import Testing

@testable import GanchoKit

@Suite("Legacy analytics cleanup")
struct LegacyAnalyticsCleanupTests {
    private static var ganchoSignal: [String: Any] {
        signal(appID: "47011A23-EF67-4337-BDC5-09A4121AE820")
    }
    private static var otherSignal: [String: Any] {
        signal(appID: "11111111-2222-3333-4444-555555555555")
    }

    private static func signal(appID: String) -> [String: Any] {
        ["appID": appID, "type": "x", "receivedAt": 788_918_400.25, "payload": ["a": "b"]]
    }

    private func withSuites(
        _ body: (_ defaults: UserDefaults, _ sdk: UserDefaults, _ sdkSuite: String) throws -> Void
    ) throws {
        let suite = "legacy-analytics-\(UUID().uuidString)"
        let sdkSuite = suite + ".sdk"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let sdk = try #require(UserDefaults(suiteName: sdkSuite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            sdk.removePersistentDomain(forName: sdkSuite)
        }
        try body(defaults, sdk, sdkSuite)
    }

    /// The signals left in a cache file that held `signals`; nil once it is deleted.
    private func remaining(after signals: Any) throws -> [[String: Any]]? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("signals-\(UUID().uuidString)")
        try JSONSerialization.data(withJSONObject: signals).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try withSuites { defaults, _, sdkSuite in
            LegacyAnalyticsCleanup.run(defaults: defaults, sdkSuite: sdkSuite, signalCache: url)
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
    }

    @Test("Leftover keys and the SDK suite go; every other preference stays")
    func preferences() throws {
        try withSuites { defaults, sdk, sdkSuite in
            for key in LegacyAnalyticsCleanup.keys { defaults.set("x", forKey: key) }
            defaults.set(3, forKey: "pasteback-count")
            sdk.set("id", forKey: "defaultUserIdentifier")

            LegacyAnalyticsCleanup.run(
                defaults: defaults, sdkSuite: sdkSuite, signalCache: nil)

            for key in LegacyAnalyticsCleanup.keys {
                #expect(defaults.object(forKey: key) == nil, "\(key)")
            }
            #expect(defaults.integer(forKey: "pasteback-count") == 3)
            #expect(sdk.object(forKey: "defaultUserIdentifier") == nil)
        }
    }

    @Test("The suite name matches the one the SDK derives from the app ID")
    func suiteName() {
        let digest = SHA256.hash(data: Data("47011A23-EF67-4337-BDC5-09A4121AE820".utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        #expect(LegacyAnalyticsCleanup.sdkSuite == "com.telemetrydeck." + hex.suffix(12))
    }

    @Test("Unsent Gancho signals go; another app's signals stay in the shared file")
    func signalCache() throws {
        #expect(try remaining(after: [Self.ganchoSignal]) == nil)
        let kept = try #require(try remaining(after: [Self.ganchoSignal, Self.otherSignal]))
        #expect(kept as NSArray == [Self.otherSignal] as NSArray)
    }
}
