import Foundation
import Testing

/// Sync delivery configuration gate. Every assertion here pins a setting whose
/// regression BREAKS CROSS-DEVICE SYNC SILENTLY — no build error, no runtime
/// error, clips just stop arriving (it cost a full debugging day to trace each
/// one). Style mirrors `ReleaseMetadataTests`: read the committed files and
/// fail loudly when the wiring drifts.
@Suite("Sync delivery configuration")
struct SyncConfigTests {
    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // GanchoKitTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // GanchoKit
            .deletingLastPathComponent()  // Packages
            .deletingLastPathComponent()  // repo root
    }

    private static func text(_ components: String...) throws -> String {
        let url = components.reduce(repoRoot) { $0.appendingPathComponent($1) }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The push entitlement key DIFFERS per platform, and a mismatched key is
    /// silently DROPPED at signing: the app then runs with no push entitlement,
    /// CloudKit never notifies it of remote changes, and inbound sync goes
    /// quiet with zero errors anywhere.
    @Test func pushEntitlementKeysMatchTheirPlatforms() throws {
        let mac = try Self.text("Apps", "GanchoMac", "Gancho.entitlements")
        #expect(
            mac.contains("<key>com.apple.developer.aps-environment</key>"),
            "macOS must use com.apple.developer.aps-environment")
        #expect(
            !mac.contains("<key>aps-environment</key>"),
            "iOS's bare aps-environment key is silently dropped when signing a macOS app")

        let ios = try Self.text("Apps", "GanchoiOS", "Gancho.entitlements")
        #expect(
            ios.contains("<key>aps-environment</key>"),
            "iOS must use the bare aps-environment key")
        #expect(
            !ios.contains("<key>com.apple.developer.aps-environment</key>"),
            "macOS's prefixed key is not iOS's push entitlement")
    }

    /// The macOS app target selects a tracked entitlements file through an
    /// app-only build-setting indirection. The direct release overrides only
    /// that custom setting, so restricted values never spill into helpers or
    /// package dependencies. iOS remains generated from project.yml.
    @Test func projectWiringSelectsPerPlatformPushEntitlements() throws {
        let project = try Self.text("project.yml")
        let packageScript = try Self.text("scripts", "package-macos-dmg.sh")
        let profileValidator = try Self.text(
            "scripts", "validate-macos-release-profile.sh")
        let directMac = try Self.text(
            "Apps", "GanchoMac", "Gancho-DirectDownload.entitlements")

        #expect(
            project.contains(
                "GANCHO_MAC_ENTITLEMENTS_PATH: Apps/GanchoMac/Gancho.entitlements"))
        #expect(
            project.contains("CODE_SIGN_ENTITLEMENTS: $(GANCHO_MAC_ENTITLEMENTS_PATH)"))
        #expect(
            packageScript.contains(
                "GANCHO_MAC_ENTITLEMENTS_PATH=Apps/GanchoMac/Gancho-DirectDownload.entitlements"))
        #expect(directMac.contains("<key>com.apple.developer.aps-environment</key>"))
        #expect(directMac.contains("<string>production</string>"))
        #expect(
            profileValidator.contains(
                #"Entitlements.com\.apple\.developer\.aps-environment"#),
            "plutil key paths must escape periods inside entitlement keys")
        #expect(
            profileValidator.contains(
                #"Entitlements.com\.apple\.application-identifier"#),
            "macOS profiles expose the qualified application identifier key")
        #expect(
            profileValidator.contains(#"com\.apple\.application-identifier"#),
            "signed-entitlement lookup must escape its dotted top-level key")
        // The bare key must appear for iOS — and never with the macOS prefix
        // stripped/duplicated ambiguity: exactly one bare occurrence.
        let bareOccurrences = project.components(separatedBy: "\n").filter {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("aps-environment:")
        }
        #expect(
            bareOccurrences.count == 1,
            "exactly ONE bare aps-environment (the iOS target); macOS uses the prefixed key")
    }

    /// CKSyncEngine only hears about remote changes while the process holds an
    /// APNs token — and NEITHER shell gets one reliably without asking:
    /// the macOS menu-bar agent (`.accessory`) never passes through the
    /// window-app activation path, and a fresh iOS install starts tokenless.
    @Test func bothShellsRegisterForRemoteNotificationsAtLaunch() throws {
        let mac = try Self.text("Apps", "GanchoMac", "GanchoMacApp.swift")
        #expect(
            mac.contains("registerForRemoteNotifications()"),
            "the macOS agent must request its APNs token explicitly at launch")

        let ios = try Self.text("Apps", "GanchoiOS", "GanchoiOSApp.swift")
        #expect(
            ios.contains("registerForRemoteNotifications()"),
            "iOS must request its APNs token explicitly at launch")
    }

    /// The shared app layer owns only lifecycle policy over `SyncEngine`; each
    /// platform shell must choose and inject the concrete CloudKit transport.
    @Test func appCoreStaysIndependentFromTheCloudKitImplementation() throws {
        let package = try Self.text("Packages", "GanchoKit", "Package.swift")
        #expect(
            package.contains(
                "name: \"GanchoAppCore\",\n            dependencies: [\"GanchoKit\", \"GanchoAI\", \"ClipboardCore\"]"
            ),
            "GanchoAppCore must not depend on GanchoSync")

        let controller = try Self.text(
            "Packages", "GanchoKit", "Sources", "GanchoAppCore", "SyncController.swift")
        #expect(!controller.contains("import GanchoSync"))
        #expect(!controller.contains("SyncEngineFactory.make"))

        for shell in [
            try Self.text("Apps", "GanchoMac", "AppModel.swift"),
            try Self.text("Apps", "GanchoiOS", "IOSAppModel.swift")
        ] {
            #expect(shell.contains("hasCloudKitEntitlement:"))
            #expect(shell.contains("makeEngine:"))
            #expect(shell.contains("SyncEngineFactory.make"))
        }
    }

    /// Sync and a restore change the library outside every curation action, so
    /// the iOS shell has to refresh Spotlight itself after each.
    @Test func iOSRefreshesSpotlightAfterSyncAndRestore() throws {
        let shell = try Self.text("Apps", "GanchoiOS", "IOSAppModel.swift")
        for (start, end) in [
            ("syncController.onStatus = {", "syncController.onIdle = {"),
            ("func finishBackupRestore(", "syncController.syncNow()")
        ] {
            let from = try #require(shell.range(of: start), "\(start)")
            let rest = shell[from.upperBound...]
            let to = try #require(rest.range(of: end), "\(end)")
            #expect(rest[..<to.lowerBound].contains("refreshSpotlight()"), "\(start)")
        }
    }

    /// iOS receives CloudKit pushes in the background only with the
    /// remote-notification background mode.
    @Test func iOSDeclaresTheRemoteNotificationBackgroundMode() throws {
        let project = try Self.text("project.yml")
        #expect(project.contains("UIBackgroundModes"))
        #expect(project.contains("- remote-notification"))
    }

    /// The macOS agent is NOT a reliable APNs target even correctly configured,
    /// so its inbound delivery is the explicit pull: the poll timer plus
    /// `pollRemoteChanges` in the adapter's start(). Removing either quietly
    /// returns macOS to "sync only works right after a reset".
    @Test func macOSKeepsTheExplicitPullPath() throws {
        let appModel = try Self.text("Apps", "GanchoMac", "AppModel.swift")
        #expect(
            appModel.contains("scheduleSyncPoll()"),
            "the macOS shell must keep its periodic sync poll")

        let adapter = try Self.text(
            "Packages", "GanchoKit", "Sources", "GanchoSync", "CKSyncEngineAdapter.swift")
        #expect(
            adapter.contains("try await pollRemoteChanges()"),
            "start() must ask the server directly — the engine's own fetch is push-fed only")
    }
}
