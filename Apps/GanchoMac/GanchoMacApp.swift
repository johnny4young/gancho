import AppKit
import ClipboardCore
import CoreSpotlight
import GanchoAppCore
import GanchoDesign
import GanchoKit
import OSLog
import ServiceManagement
import SwiftUI

/// Menu-bar agent. The panel (⇧⌘V) is the primary surface; the status-item
/// menu is the secondary, glanceable one.
@main
struct GanchoMacApp: App {
    // Menu-bar agent lifecycle (see GanchoAppDelegate): keeps the app resident
    // when the last auxiliary window closes, instead of quitting.
    @NSApplicationDelegateAdaptor(GanchoAppDelegate.self) private var appDelegate
    @State private var model: AppModel

    init() {
        GanchoSingleInstance.activateExistingAndExitIfNeeded()
        Task.detached(priority: .userInitiated) { GanchoFonts.registerIfNeeded() }
        let model = AppModel()
        _model = State(initialValue: model)
        GanchoRuntime.model = model
        GanchoDeepLinks.model = model
    }

    var body: some Scene {
        Settings {
            SettingsView()
                .environment(model)
                .ganchoTinted()
        }
    }
}

@MainActor
private enum GanchoRuntime {
    static var model: AppModel?
    static let statusItem = StatusItemController()
    private static var sharedMenu: MenuBarMenu?
    static func menuBarMenu(for model: AppModel) -> MenuBarMenu {
        if let sharedMenu { return sharedMenu }
        let menu = MenuBarMenu(model: model)
        sharedMenu = menu
        return menu
    }
    static let menuBarLifecycleGuard = GanchoMenuBarLifecycleGuard()

    static var needsRegularActivationForUITests: Bool {
        CommandLine.arguments.contains("-open-panel-on-launch")
            || CommandLine.arguments.contains("-regular-activation-for-ui-tests")
    }

    static var suppressesMenuBarNoticeForTests: Bool {
        !SingleInstancePolicy.shouldEnforce(
            environment: ProcessInfo.processInfo.environment,
            arguments: CommandLine.arguments)
            || CommandLine.arguments.contains("-remove-menu-bar-affordance-after-launch")
    }

    #if DEBUG
        /// Per-launch nonce used by UI tests to validate distributed menu commands.
        static let commandNonce: String = {
            let arguments = CommandLine.arguments
            if let index = arguments.firstIndex(of: "-command-nonce"), index + 1 < arguments.count {
                return arguments[index + 1]
            }
            return UUID().uuidString
        }()

        static var removesMenuBarAffordanceForUITests: Bool {
            CommandLine.arguments.contains("-remove-menu-bar-affordance-after-launch")
        }

        static var deepLinkForUITests: URL? {
            let arguments = CommandLine.arguments
            guard let index = arguments.firstIndex(of: "-open-deep-link-on-launch"),
                index + 1 < arguments.count
            else { return nil }
            return URL(string: arguments[index + 1])
        }
    #endif
}

@MainActor
private enum GanchoSingleInstance {
    private static let legacyHelperExecutable = "GanchoMenuBarHelper"

    /// Defers a duplicate launch to the running copy instead of killing it.
    static func activateExistingAndExitIfNeeded() {
        guard
            SingleInstancePolicy.shouldEnforce(
                environment: ProcessInfo.processInfo.environment,
                arguments: CommandLine.arguments),
            let bundleIdentifier = Bundle.main.bundleIdentifier
        else { return }

        let currentProcessID = ProcessInfo.processInfo.processIdentifier
        let running = NSRunningApplication.runningApplications(
            withBundleIdentifier: bundleIdentifier)
        let candidates = running.map {
            SingleInstancePolicy.RunningInstance(
                processID: $0.processIdentifier,
                isTerminated: $0.isTerminated,
                isLegacyHelper: $0.executableURL?.lastPathComponent == legacyHelperExecutable,
                launchDate: $0.launchDate)
        }
        if let existingID = SingleInstancePolicy.existingInstance(
            among: candidates,
            currentProcessID: currentProcessID,
            currentLaunchDate: NSRunningApplication.current.launchDate),
            let existing = running.first(where: { $0.processIdentifier == existingID })
        {
            if let bundleURL = existing.bundleURL {
                _ = NSWorkspace.shared.open(bundleURL)
            } else {
                existing.activate()
            }
            exit(0)
        }
    }
}

/// Retires legacy external helper agents left behind by upgrades from pre-single-process
/// builds. Skipped in Debug so development runs never touch the installed app's registration.
@MainActor
private enum LegacyMenuBarHelperCleanup {
    private static let legacyAgentPlistNames = [
        "com.johnny4young.gancho.menubar-helper.agent.plist",
        "com.johnny4young.gancho.menubar-helper.plist"
    ]
    private static let legacyExecutableName = "GanchoMenuBarHelper"

    static func retireIfNeeded() {
        #if !DEBUG
            let currentBundleID = Bundle.main.bundleIdentifier
            Task { @MainActor in
                for plistName in legacyAgentPlistNames {
                    let service = SMAppService.agent(plistName: plistName)
                    if service.status != .notRegistered {
                        try? await service.unregister()
                    }
                }
                for app in NSWorkspace.shared.runningApplications
                where app.executableURL?.lastPathComponent == legacyExecutableName
                    && (app.bundleIdentifier == nil
                        || app.bundleIdentifier == currentBundleID
                        || app.bundleIdentifier?.hasPrefix("com.johnny4young.gancho") == true)
                {
                    _ = app.terminate()
                }
            }
        #endif
    }
}

/// A menu-bar agent must outlive its windows. Returning `false` from
/// `applicationShouldTerminateAfterLastWindowClosed` and disabling Automatic
/// Termination keeps Gancho resident until an explicit Quit (⌘Q).
@MainActor
final class GanchoAppDelegate: NSObject, NSApplicationDelegate {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.johnny4young.gancho",
        category: "lifecycle")

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.logger.notice("Gancho launched")
        NSApp.setActivationPolicy(
            GanchoRuntime.needsRegularActivationForUITests
                ? .regular : .accessory)
        if CommandLine.arguments.contains("-regular-activation-for-ui-tests") {
            _ = NSRunningApplication.current.activate(options: [.activateAllWindows])
        }

        let savedAppearance = GanchoRuntime.model?.appearance ?? .auto
        NSApp.appearance = savedAppearance.nsAppearance

        ProcessInfo.processInfo.disableAutomaticTermination(
            "Gancho runs as a resident menu-bar agent")

        // CKSyncEngine needs explicit APNs registration for an accessory app
        // with no key window; free/signed-out users get a benign failure.
        NSApp.registerForRemoteNotifications()

        LegacyMenuBarHelperCleanup.retireIfNeeded()
        #if DEBUG
            startMenuBarCommandChannelForUITests()
        #endif
        establishMenuBarPresence()

        #if DEBUG
            if let deepLink = GanchoRuntime.deepLinkForUITests {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(300))
                    GanchoDeepLinks.open(deepLink)
                    if GanchoRuntime.needsRegularActivationForUITests {
                        _ = NSRunningApplication.current.activate(options: [.activateAllWindows])
                    }
                }
            }
        #endif
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication, hasVisibleWindows flag: Bool
    ) -> Bool {
        if MenuBarNoticePolicy.shouldOpenPanelOnReopen(
            inDockFallback: GanchoRuntime.menuBarLifecycleGuard.isInDockFallback,
            hasVisibleWindows: flag),
            let model = GanchoRuntime.model
        {
            model.panel.show(model: model)
            return false
        }
        return true
    }

    #if DEBUG
        private func startMenuBarCommandChannelForUITests() {
            let center = DistributedNotificationCenter.default()
            for command in GanchoMenuBarCommand.allCases {
                center.addObserver(
                    self,
                    selector: #selector(receiveMenuBarCommand(_:)),
                    name: command.distributedNotificationName,
                    object: nil,
                    suspensionBehavior: .deliverImmediately)
            }
        }

        @objc private func receiveMenuBarCommand(_ notification: Notification) {
            guard
                let command = GanchoMenuBarCommand.command(
                    forDistributedNotification: notification.name),
                let token = notification.object as? String,
                token == GanchoRuntime.commandNonce,
                let model = GanchoRuntime.model
            else { return }

            command.perform(on: model)
        }
    #endif

    private func establishMenuBarPresence() {
        guard let model = GanchoRuntime.model else { return }
        GanchoRuntime.statusItem.attach(
            model: model, menu: GanchoRuntime.menuBarMenu(for: model))
        GanchoRuntime.menuBarLifecycleGuard.monitor(
            statusItem: GanchoRuntime.statusItem,
            model: model,
            keepsRegularActivationForUITests: GanchoRuntime.needsRegularActivationForUITests,
            suppressNoticeForTests: GanchoRuntime.suppressesMenuBarNoticeForTests)
        #if DEBUG
            if GanchoRuntime.removesMenuBarAffordanceForUITests {
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(4))
                    GanchoRuntime.statusItem.detach()
                }
            }
        #endif
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.logger.notice("Gancho terminating")
        #if DEBUG
            DistributedNotificationCenter.default().removeObserver(self)
        #endif
        GanchoRuntime.menuBarLifecycleGuard.stop()
    }

    func application(
        _ application: NSApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {}

    func application(
        _ application: NSApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        GanchoRuntime.model?.diagnostics.record(
            String(localized: "Sync"),
            String(
                localized:
                    "Couldn’t subscribe to iCloud change notifications; inbound sync may lag."))
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        urls.forEach(GanchoDeepLinks.open)
    }

    func application(
        _ application: NSApplication,
        continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
    ) -> Bool {
        guard userActivity.activityType == CSSearchableItemActionType,
            let model = GanchoRuntime.model
        else { return false }
        NSApp.activate(ignoringOtherApps: true)
        model.panel.show(model: model)
        return true
    }
}

@MainActor
private enum GanchoDeepLinks {
    static weak var model: AppModel?

    static func open(_ url: URL) {
        guard url.scheme == "gancho" else { return }

        switch url.host?.lowercased() {
        case "settings":
            guard let model else { return }
            model.settingsWindow.show(model: model)
        case "panel":
            guard let model else { return }
            model.panel.show(model: model)
        default:
            return
        }
    }
}
