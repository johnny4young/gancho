import CryptoKit
import Foundation
import Testing

@testable import GanchoKit

@Suite("Legacy analytics cleanup")
struct LegacyAnalyticsCleanupTests {
    private static func signals(_ appIDs: String...) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: appIDs.map {
                ["appID": $0, "type": "x", "receivedAt": 788_918_400.25, "payload": ["a": "b"]]
            })
    }

    private static let gancho = "47011A23-EF67-4337-BDC5-09A4121AE820"
    private static let other = "11111111-2222-3333-4444-555555555555"

    private func withDefaults(_ body: (UserDefaults, _ suite: String) throws -> Void) throws {
        let suite = "legacy-analytics-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults, suite)
    }

    private struct Outcome {
        /// Nil when the file is gone.
        let contents: Data?
        let isDone: Bool
    }

    /// Runs the file step on a cache holding `contents`.
    private func clean(
        _ contents: Data?, beforeWrite: (URL) throws -> Void = { _ in }
    ) throws -> Outcome {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("signals-\(UUID().uuidString)")
        try contents?.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        var isDone = false
        try withDefaults { defaults, _ in
            LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults) {
                try? beforeWrite(url)
            }
            isDone = defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey)
        }
        return Outcome(contents: try? Data(contentsOf: url), isDone: isDone)
    }

    @Test("Leftover keys and the SDK suite go; every other preference stays")
    func preferences() throws {
        let leftovers = [
            "telemetry-consent", "telemetry-opted-out", "telemetry-activation.started-at",
            "telemetry-activation.onboarding_completed", "telemetry-activation.first_capture",
            "telemetry-activation.first_search", "telemetry-activation.first_successful_reuse",
            "telemetry-activation.first_board_created",
            "telemetry-activation.first_snippet_created", "paywall-shown-freeLimitReached",
            "paywall-shown-proFeatureTouched", "paywall-shown-settingsPro",
            "onboarding-completed-at", "upgrade-started", "upgrade-completed", "dev-actions-run"
        ]
        try withDefaults { defaults, _ in
            try withDefaults { sdk, sdkSuite in
                for key in leftovers { defaults.set("x", forKey: key) }
                defaults.set(3, forKey: "pasteback-count")
                sdk.set("id", forKey: "defaultUserIdentifier")

                LegacyAnalyticsCleanup.removePreferences(in: defaults, sdkSuite: sdkSuite)

                for key in leftovers { #expect(defaults.object(forKey: key) == nil, "\(key)") }
                #expect(defaults.integer(forKey: "pasteback-count") == 3)
                #expect(sdk.object(forKey: "defaultUserIdentifier") == nil)
            }
        }
    }

    @Test("The suite name matches the one the SDK derives from the app ID")
    func suiteName() {
        let hex = SHA256.hash(data: Data(Self.gancho.utf8))
            .map { String(format: "%02x", $0) }.joined()
        #expect(LegacyAnalyticsCleanup.sdkSuite == "com.telemetrydeck." + hex.suffix(12))
    }

    @Test("A file that held only Gancho's signals is deleted")
    func onlyGancho() throws {
        let outcome = try clean(Self.signals(Self.gancho, Self.gancho))
        #expect(outcome.contents == nil)
        #expect(outcome.isDone)
    }

    @Test("Another app's signals stay in a mixed file")
    func mixed() throws {
        let outcome = try clean(Self.signals(Self.gancho, Self.other))
        let kept = try JSONSerialization.jsonObject(with: #require(outcome.contents)) as? NSArray
        let expected = try JSONSerialization.jsonObject(with: Self.signals(Self.other)) as? NSArray
        #expect(kept == expected)
        #expect(outcome.isDone)
    }

    @Test("A file without Gancho's signals keeps its exact bytes, even when empty")
    func withoutGancho() throws {
        for contents in [Data("[]".utf8), try Self.signals(Self.other)] {
            let outcome = try clean(contents)
            #expect(outcome.contents == contents)
            #expect(outcome.isDone)
        }
    }

    @Test("No file means nothing is left to do")
    func missing() throws {
        #expect(try clean(nil).isDone)
    }

    @Test("Signals another app writes meanwhile survive, and the next launch retries")
    func concurrentWrite() throws {
        for before in [
            try Self.signals(Self.gancho), try Self.signals(Self.gancho, Self.other)
        ] {
            let written = try Self.signals(Self.gancho, Self.other, Self.other)
            let outcome = try clean(before) { try written.write(to: $0) }
            #expect(outcome.contents == written)
            #expect(!outcome.isDone)
        }
    }

    @Test("A file another app takes meanwhile is checked again on the next launch")
    func concurrentRemoval() throws {
        let outcome = try clean(Self.signals(Self.gancho)) {
            try FileManager.default.removeItem(at: $0)
        }
        #expect(!outcome.isDone)
    }

    @Test("An unreadable or half-written file is left for the next launch")
    func unreadable() throws {
        let partial = Data(try Self.signals(Self.gancho).dropLast(4))
        let outcome = try clean(partial)
        #expect(outcome.contents == partial)
        #expect(!outcome.isDone)

        try withDefaults { defaults, _ in
            // A directory fails to read without counting as a missing file.
            LegacyAnalyticsCleanup.cleanSignalCache(
                at: FileManager.default.temporaryDirectory, defaults: defaults)
            #expect(!defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
        }
    }

    /// A cache file and the defaults that outlive each launch.
    private func withCache(_ body: (URL, UserDefaults) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("signals-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try withDefaults { defaults, _ in try body(url, defaults) }
    }

    @Test(
        "The same unparseable bytes are deleted on the next launch",
        arguments: [#"[{"appID":"47011A23-EF67"#, #"{"appID":"47011A23-EF67"}"#])
    func abandoned(contents: String) throws {
        try withCache { url, defaults in
            try Data(contents.utf8).write(to: url)
            LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults)
            #expect(FileManager.default.fileExists(atPath: url.path))
            #expect(!defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))

            LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults)
            #expect(!FileManager.default.fileExists(atPath: url.path))
            #expect(defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
            #expect(defaults.object(forKey: LegacyAnalyticsCleanup.unparseableDigestKey) == nil)
        }
    }

    @Test("Different unparseable bytes on each launch are kept")
    func changing() throws {
        try withCache { url, defaults in
            for contents in ["[", "[{", "[{}"] {
                try Data(contents.utf8).write(to: url)
                LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults)
                #expect(try Data(contentsOf: url) == Data(contents.utf8))
                #expect(!defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
            }

            try FileManager.default.removeItem(at: url)
            LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults)
            #expect(defaults.object(forKey: LegacyAnalyticsCleanup.unparseableDigestKey) == nil)
        }
    }

    @Test("A file that parses in between starts the wait over")
    func startsOver() throws {
        let broken = Data(#"[{"appID":"47011A23-EF67"#.utf8)
        try withCache { url, defaults in
            try broken.write(to: url)
            LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults)
            // Parses, but stays because it changes meanwhile.
            try Self.signals(Self.gancho).write(to: url)
            LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults) {
                try? Self.signals(Self.other).write(to: url)
            }
            try broken.write(to: url)
            LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults)

            #expect(try Data(contentsOf: url) == broken)
            #expect(!defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
        }
    }

    @Test("A failed write is retried on the next launch")
    func failedWrite() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("signals-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("cache")
        let setMode = { (mode: Int) in
            try FileManager.default.setAttributes(
                [.posixPermissions: mode], ofItemAtPath: folder.path)
        }
        defer {
            try? setMode(0o700)
            try? FileManager.default.removeItem(at: folder)
        }
        for contents in [
            try Self.signals(Self.gancho), try Self.signals(Self.gancho, Self.other)
        ] {
            try setMode(0o700)
            try contents.write(to: url)
            try setMode(0o500)
            try withDefaults { defaults, _ in
                LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults)
                #expect(!defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
            }
            #expect(try Data(contentsOf: url) == contents)
        }
    }

    @Test("Once done, later launches leave the file alone")
    func runsOnce() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("signals-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        let contents = try Self.signals(Self.gancho)
        try contents.write(to: url)
        try withDefaults { defaults, _ in
            defaults.set(true, forKey: LegacyAnalyticsCleanup.signalsDoneKey)
            LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults)
        }
        #expect(try Data(contentsOf: url) == contents)
    }
}
