import Foundation
import Testing

@testable import GanchoKit

@Suite("Transport-neutral sync policy")
struct SyncPolicyTests {
    @Test(
        "Sync requires Pro, iCloud, and the transport entitlement",
        arguments: [
            (UserTier.pro, true, true, true),
            (.pro, false, true, false),
            (.pro, true, false, false),
            (.free, true, true, false),
            (.free, false, false, false)
        ])
    func enablementTruthTable(
        tier: UserTier,
        iCloudAvailable: Bool,
        hasEntitlement: Bool,
        expected: Bool
    ) {
        #expect(
            SyncEnablement.canSync(
                tier: tier,
                iCloudAvailable: iCloudAvailable,
                hasCloudKitEntitlement: hasEntitlement) == expected)
        // The opt-in never widens where sync can run.
        #expect(
            SyncEnablement.shouldEnable(
                tier: tier,
                optIn: .enabled,
                iCloudAvailable: iCloudAvailable,
                hasCloudKitEntitlement: hasEntitlement) == expected)
    }

    @Test(
        "Where sync is possible, only this device's answer starts it",
        arguments: [
            (SyncOptIn.notAsked, false), (.disabled, false), (.pausedAfterPurge, false),
            (.alreadySyncing, true), (.enabled, true)
        ])
    func enablementFollowsTheOptIn(optIn: SyncOptIn, expected: Bool) {
        #expect(
            SyncEnablement.shouldEnable(tier: .pro, optIn: optIn, iCloudAvailable: true)
                == expected)
    }

    @Test("pausedAfterPurge disables sync without re-asking and survives relaunch")
    func pausedAfterPurgePersistsWithoutPrompt() throws {
        let device = try Device()
        defer { device.remove() }
        #expect(!SyncOptIn.pausedAfterPurge.allowsSync)
        #expect(!SyncOptIn.pausedAfterPurge.needsAnswer)

        SyncOptIn.pausedAfterPurge.save(to: device.defaults)
        #expect(device.loadOptIn() == .pausedAfterPurge)

        let encoded = try JSONEncoder().encode(SyncInterruption.iCloudDataDeleted)
        #expect(
            try JSONDecoder().decode(SyncInterruption.self, from: encoded) == .iCloudDataDeleted)
    }

    @Test("A device that never synced starts unanswered, whatever its plan")
    func freshDeviceIsNotAsked() throws {
        let device = try Device()
        defer { device.remove() }

        #expect(device.loadOptIn() == .notAsked)
        #expect(device.defaults.string(forKey: SyncOptIn.storageKey) == nil)
    }

    @Test("A device with sync state keeps syncing after the update", arguments: [false, true])
    func existingInstallKeepsSyncing(onlyPollState: Bool) throws {
        let device = try Device()
        defer { device.remove() }
        let file = onlyPollState ? SyncStateStore.pollURL(for: device.stateURL) : device.stateURL
        try Data("state".utf8).write(to: file)

        #expect(device.loadOptIn() == .alreadySyncing)
        // A sync reset deletes the file; the device must not go back to unanswered.
        try FileManager.default.removeItem(at: file)
        #expect(device.loadOptIn() == .alreadySyncing)
    }

    @Test("An answer outlives a relaunch and wins over existing sync state")
    func answerSurvivesRelaunch() throws {
        let device = try Device()
        defer { device.remove() }
        try Data("state".utf8).write(to: device.stateURL)

        SyncOptIn.disabled.save(to: device.defaults)
        #expect(device.loadOptIn() == .disabled)
        SyncOptIn.enabled.save(to: device.defaults)
        #expect(device.loadOptIn() == .enabled)
    }

    /// Throwaway defaults and a throwaway folder for the sync state files.
    private struct Device {
        let suite: String
        let defaults: UserDefaults
        let directory: URL
        var stateURL: URL { directory.appendingPathComponent(SyncStateStore.filename) }

        init() throws {
            let name = "gancho.sync-opt-in.\(UUID().uuidString)"
            suite = name
            defaults = try #require(UserDefaults(suiteName: name))
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
        }

        func loadOptIn() -> SyncOptIn {
            SyncOptIn.load(from: defaults, syncStateURL: stateURL)
        }

        func remove() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @Test("Opaque sync state round-trips at the composition-root location")
    func fileStateStoreRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sync-state-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: url) }
        let stateStore = SyncStateStore.file(at: url)
        let state = Data("opaque-state".utf8)

        #expect(stateStore.load() == nil)
        try stateStore.save(state)

        #expect(stateStore.load() == state)
    }
}
