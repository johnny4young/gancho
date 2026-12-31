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

    @Test("No file means nothing is left to do and clears stored attempts")
    func missing() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("signals-\(UUID().uuidString)")
        for priorAttempts: Int? in [nil, 1] {
            try withDefaults { defaults, _ in
                if let priorAttempts {
                    defaults.set(priorAttempts, forKey: LegacyAnalyticsCleanup.signalsAttemptsKey)
                }
                LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults)
                #expect(defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
                #expect(defaults.object(forKey: LegacyAnalyticsCleanup.signalsAttemptsKey) == nil)
            }
        }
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
            #expect(defaults.integer(forKey: LegacyAnalyticsCleanup.signalsAttemptsKey) == 1)
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("signals-dir-\(UUID().uuidString)", isDirectory: false)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try withDefaults { defaults, _ in
            LegacyAnalyticsCleanup.cleanSignalCache(at: dir, defaults: defaults)
            #expect(!defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
            #expect(defaults.integer(forKey: LegacyAnalyticsCleanup.signalsAttemptsKey) == 1)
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

    @Test("Non-array JSON stops retrying after the attempt cap")
    func nonArrayCapsRetries() throws {
        for contents in [Data("{}".utf8), Data("42".utf8)] {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("signals-\(UUID().uuidString)")
            try contents.write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            try withDefaults { defaults, _ in
                for attempt in 1..<LegacyAnalyticsCleanup.maxAttempts {
                    LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults)
                    #expect(!defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
                    #expect(
                        defaults.integer(forKey: LegacyAnalyticsCleanup.signalsAttemptsKey)
                            == attempt)
                    let actual = try Data(contentsOf: url)
                    #expect(actual == contents)
                }
                LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults)
                #expect(defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
                #expect(defaults.object(forKey: LegacyAnalyticsCleanup.signalsAttemptsKey) == nil)
                let final = try Data(contentsOf: url)
                #expect(final == contents)
            }
        }
    }

    @Test("An oversized file is left untouched and stops retrying after the cap")
    func oversizedFileCapsRetries() throws {
        let contents = try Self.signals(Self.gancho, Self.other)
        #expect(contents.count > 64)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("signals-\(UUID().uuidString)")
        try contents.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try withDefaults { defaults, _ in
            for attempt in 1..<LegacyAnalyticsCleanup.maxAttempts {
                LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults, maxBytes: 64)
                #expect(!defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
                #expect(
                    defaults.integer(forKey: LegacyAnalyticsCleanup.signalsAttemptsKey) == attempt)
                let actual = try Data(contentsOf: url)
                #expect(actual == contents)
            }
            LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults, maxBytes: 64)
            #expect(defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
            #expect(defaults.object(forKey: LegacyAnalyticsCleanup.signalsAttemptsKey) == nil)
            let final = try Data(contentsOf: url)
            #expect(final == contents)
        }
    }

    @Test("A file whose size equals maxBytes is still cleaned")
    func exactMaxBytesIsCleaned() throws {
        let contents = try Self.signals(Self.gancho, Self.other)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("signals-\(UUID().uuidString)")
        try contents.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try withDefaults { defaults, _ in
            LegacyAnalyticsCleanup.cleanSignalCache(
                at: url, defaults: defaults, maxBytes: contents.count)
            #expect(defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
            #expect(defaults.object(forKey: LegacyAnalyticsCleanup.signalsAttemptsKey) == nil)
        }
        let kept = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSArray
        let expected = try JSONSerialization.jsonObject(with: Self.signals(Self.other)) as? NSArray
        #expect(kept == expected)
    }

    @Test("Transient malformed JSON recovers and clears stored attempts")
    func transientMalformedJSONRecovers() throws {
        let valid = try Self.signals(Self.gancho, Self.other)
        let partial = Data(valid.dropLast(4))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("signals-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try withDefaults { defaults, _ in
            try partial.write(to: url)
            for attempt in 1..<LegacyAnalyticsCleanup.maxAttempts {
                LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults)
                #expect(!defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
                #expect(
                    defaults.integer(forKey: LegacyAnalyticsCleanup.signalsAttemptsKey) == attempt)
            }
            try valid.write(to: url)
            LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults)
            #expect(defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
            #expect(defaults.object(forKey: LegacyAnalyticsCleanup.signalsAttemptsKey) == nil)
        }
        let kept = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSArray
        let expected = try JSONSerialization.jsonObject(with: Self.signals(Self.other)) as? NSArray
        #expect(kept == expected)
    }

    @Test("Concurrent modification or removal does not exhaust the retry budget")
    func concurrentChangePreservesAttemptBudget() throws {
        let before = try Self.signals(Self.gancho)
        let written = try Self.signals(Self.gancho, Self.other)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("signals-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try withDefaults { defaults, _ in
            for _ in 0...LegacyAnalyticsCleanup.maxAttempts {
                try before.write(to: url)
                LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults) {
                    try? written.write(to: url)
                }
                #expect(try Data(contentsOf: url) == written)
                #expect(!defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
                #expect(defaults.object(forKey: LegacyAnalyticsCleanup.signalsAttemptsKey) == nil)
            }
            for _ in 0...LegacyAnalyticsCleanup.maxAttempts {
                try before.write(to: url)
                LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults) {
                    try? FileManager.default.removeItem(at: url)
                }
                #expect(!defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
                #expect(defaults.object(forKey: LegacyAnalyticsCleanup.signalsAttemptsKey) == nil)
            }
        }
    }

    @Test("A file growing past maxBytes before write aborts as a concurrent change")
    func fileGrowingPastMaxBytesDuringBeforeWriteAborts() throws {
        let before = try Self.signals(Self.gancho)
        let grown = try Self.signals(Self.gancho, Self.other, Self.other)
        #expect(grown.count > before.count)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("signals-\(UUID().uuidString)")
        try before.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try withDefaults { defaults, _ in
            LegacyAnalyticsCleanup.cleanSignalCache(
                at: url, defaults: defaults, maxBytes: before.count
            ) {
                try? grown.write(to: url)
            }
            let actual = try Data(contentsOf: url)
            #expect(actual == grown)
            #expect(!defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
            #expect(defaults.object(forKey: LegacyAnalyticsCleanup.signalsAttemptsKey) == nil)
        }
    }

    @Test("Negative and overflowing stored attempt counts are handled safely")
    func clampsAndGuardsStoredAttempts() throws {
        let contents = Data("{}".utf8)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("signals-\(UUID().uuidString)")
        try contents.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        try withDefaults { defaults, _ in
            defaults.set(-5, forKey: LegacyAnalyticsCleanup.signalsAttemptsKey)
            LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults)
            #expect(!defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
            #expect(defaults.integer(forKey: LegacyAnalyticsCleanup.signalsAttemptsKey) == 1)
        }

        try withDefaults { defaults, _ in
            defaults.set(Int.max, forKey: LegacyAnalyticsCleanup.signalsAttemptsKey)
            LegacyAnalyticsCleanup.cleanSignalCache(at: url, defaults: defaults)
            #expect(defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
            #expect(defaults.object(forKey: LegacyAnalyticsCleanup.signalsAttemptsKey) == nil)
        }
    }

    @Test("Oversized symlinks and negative maxBytes fail safely without cleaning")
    func oversizedSymlinkAndNegativeLimit() throws {
        let contents = try Self.signals(Self.gancho, Self.other)
        #expect(contents.count > 64)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("signals-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("target")
        let link = folder.appendingPathComponent("link")
        try contents.write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        try withDefaults { defaults, _ in
            LegacyAnalyticsCleanup.cleanSignalCache(at: link, defaults: defaults, maxBytes: 64)
            #expect(!defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
            #expect(defaults.integer(forKey: LegacyAnalyticsCleanup.signalsAttemptsKey) == 1)
            let targetBytes = try Data(contentsOf: target)
            #expect(targetBytes == contents)
        }

        try withDefaults { defaults, _ in
            LegacyAnalyticsCleanup.cleanSignalCache(at: target, defaults: defaults, maxBytes: -1)
            #expect(!defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
            #expect(defaults.integer(forKey: LegacyAnalyticsCleanup.signalsAttemptsKey) == 1)
            let targetBytes = try Data(contentsOf: target)
            #expect(targetBytes == contents)
        }
    }
}

extension LegacyAnalyticsCleanupTests {
    @Test("A broken symlink retries until the attempt cap instead of marking missing")
    func brokenSymlinkCapsRetries() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("signals-broken-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let missingTarget = folder.appendingPathComponent("missing")
        let link = folder.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: missingTarget)

        try withDefaults { defaults, _ in
            for attempt in 1..<LegacyAnalyticsCleanup.maxAttempts {
                LegacyAnalyticsCleanup.cleanSignalCache(at: link, defaults: defaults)
                #expect(!defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
                #expect(
                    defaults.integer(forKey: LegacyAnalyticsCleanup.signalsAttemptsKey) == attempt)
            }
            LegacyAnalyticsCleanup.cleanSignalCache(at: link, defaults: defaults)
            #expect(defaults.bool(forKey: LegacyAnalyticsCleanup.signalsDoneKey))
            #expect(defaults.object(forKey: LegacyAnalyticsCleanup.signalsAttemptsKey) == nil)
        }
    }
}
