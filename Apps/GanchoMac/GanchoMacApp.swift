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
    @AppStorage(AppLanguage.storageKey) private var languageRaw = AppLanguage.system.rawValue

    init() {
        GanchoSingleInstance.deferOrReplaceExisting()
        Task.detached(priority: .userInitiated) { GanchoFonts.registerIfNeeded() }
        let model = AppModel()
        _model = State(initialValue: model)
        GanchoRuntime.model = model
        GanchoDeepLinks.model = model
    }

    var body: some Scene {
        Settings {
            EmptyView()
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                let language = AppLanguage(rawValue: languageRaw) ?? .system
                Button(language.localizedString("Settings…")) {
                    model.settingsWindow.show(model: model)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .help) {
                let language = AppLanguage(rawValue: languageRaw) ?? .system
                Button(language.localizedString("Keyboard shortcuts")) {
                    NotificationCenter.default.post(
                        name: .ganchoToggleShortcuts, object: NSApp.keyWindow)
                }
                .keyboardShortcut("/", modifiers: .command)
            }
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

        /// Seconds after the removal to re-create the item, so UI tests reach the restore path.
        static var menuBarAffordanceRestoreDelayForUITests: Double? {
            let arguments = CommandLine.arguments
            guard let index = arguments.firstIndex(of: "-restore-menu-bar-affordance-after"),
                index + 1 < arguments.count
            else { return nil }
            return Double(arguments[index + 1])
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

/// Keeps one Gancho per bundle id. A duplicate launch pings the oldest running
/// copy and defers to it when it answers with the same or a newer build; a copy
/// that is an older build, or silent past its launch grace, is replaced.
@MainActor
private enum GanchoSingleInstance {
    private static let replyTimeout: TimeInterval = 2
    private static let gracefulQuitTimeout: TimeInterval = 3
    private static let forcedQuitTimeout: TimeInterval = 0.5
    private static let maxReplacements = 4
    private static var responder: SingleInstanceResponder?
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.johnny4young.gancho",
        category: "lifecycle")

    static func deferOrReplaceExisting() {
        guard
            SingleInstancePolicy.shouldEnforce(
                environment: ProcessInfo.processInfo.environment,
                arguments: CommandLine.arguments),
            let bundleIdentifier = Bundle.main.bundleIdentifier
        else { return }

        let names = SingleInstanceResponder.Names(bundleIdentifier: bundleIdentifier)
        let currentProcessID = ProcessInfo.processInfo.processIdentifier
        let currentBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String

        for round in 0...maxReplacements {
            let running = NSRunningApplication.runningApplications(
                withBundleIdentifier: bundleIdentifier)
            let candidates = running.map {
                SingleInstancePolicy.RunningInstance(
                    processID: $0.processIdentifier,
                    isTerminated: $0.isTerminated
                        || SingleInstancePolicy.processHasExited($0.processIdentifier),
                    isLegacyHelper: $0.executableURL?.lastPathComponent
                        == LegacyMenuBarHelperCleanup.executableName,
                    launchDate: $0.launchDate,
                    isFinishedLaunching: $0.isFinishedLaunching)
            }
            guard
                let incumbentID = SingleInstancePolicy.existingInstance(
                    among: candidates,
                    currentProcessID: currentProcessID,
                    currentLaunchDate: NSRunningApplication.current.launchDate),
                let incumbent = candidates.first(where: { $0.processID == incumbentID }),
                let app = running.first(where: { $0.processIdentifier == incumbentID })
            else { break }
            // Out of rounds with a copy still standing: never run beside it.
            guard round < maxReplacements else { activateAndExit(app) }

            let reply = ping(incumbentID, names: names)
            switch SingleInstancePolicy.decision(
                incumbent: incumbent, reply: reply, currentBuild: currentBuild, now: Date())
            {
            case .deferTo:
                activateAndExit(app)
            case .replace:
                logger.notice(
                    "Replacing \(reply == nil ? "an unresponsive" : "an older", privacy: .public) Gancho instance"
                )
                if !quit(app) {
                    logger.error("Couldn’t quit the running Gancho instance; deferring to it")
                    activateAndExit(app)
                }
            }
        }

        responder = SingleInstanceResponder(names: names, build: currentBuild ?? "")
    }

    private static func activateAndExit(_ app: NSRunningApplication) -> Never {
        if let bundleURL = app.bundleURL {
            _ = NSWorkspace.shared.open(bundleURL)
        } else {
            app.activate()
        }
        exit(0)
    }

    /// Spins the run loop: this runs in `App.init`, before `NSApplication` does.
    private static func ping(
        _ processID: Int32, names: SingleInstanceResponder.Names
    ) -> SingleInstancePolicy.Reply? {
        let collector = SingleInstanceReplyCollector(
            nonce: UUID().uuidString, expectedProcessID: processID)
        let center = DistributedNotificationCenter.default()
        center.addObserver(
            collector, selector: #selector(SingleInstanceReplyCollector.receive(_:)),
            name: names.reply, object: nil, suspensionBehavior: .deliverImmediately)
        defer { center.removeObserver(collector) }
        center.postNotificationName(
            names.ping,
            object: SingleInstancePolicy.pingPayload(
                nonce: collector.nonce, targetProcessID: processID),
            userInfo: nil, deliverImmediately: true)
        waitUntil(timeout: replyTimeout) { collector.reply != nil }
        return collector.reply
    }

    /// Asks the kernel too: under load `isTerminated` can trail the exit by seconds,
    /// and reading that as a failed quit would reopen the copy just replaced.
    private static func quit(_ app: NSRunningApplication) -> Bool {
        let processID = app.processIdentifier
        let hasExited = { app.isTerminated || SingleInstancePolicy.processHasExited(processID) }
        if app.terminate() {
            waitUntil(timeout: gracefulQuitTimeout, hasExited)
        }
        if !hasExited() {
            app.forceTerminate()
            waitUntil(timeout: forcedQuitTimeout, hasExited)
        }
        return hasExited()
    }

    private static func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }
}

/// Answers a newer launch's ping on the main thread, which is the liveness it checks.
@MainActor
private final class SingleInstanceResponder: NSObject {
    struct Names {
        let ping: Notification.Name
        let reply: Notification.Name

        init(bundleIdentifier: String) {
            ping = Notification.Name("\(bundleIdentifier).single-instance.ping")
            reply = Notification.Name("\(bundleIdentifier).single-instance.reply")
        }
    }

    private let names: Names
    private let build: String

    init(names: Names, build: String) {
        self.names = names
        self.build = build
        super.init()
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(receivePing(_:)), name: names.ping, object: nil,
            suspensionBehavior: .deliverImmediately)
    }

    @objc private func receivePing(_ notification: Notification) {
        let processID = ProcessInfo.processInfo.processIdentifier
        guard let payload = notification.object as? String,
            let nonce = SingleInstancePolicy.nonceToAnswer(
                pingPayload: payload, processID: processID)
        else { return }
        let reply = SingleInstancePolicy.Reply(nonce: nonce, processID: processID, build: build)
        DistributedNotificationCenter.default().postNotificationName(
            names.reply, object: reply.payload, userInfo: nil, deliverImmediately: true)
    }
}

@MainActor
private final class SingleInstanceReplyCollector: NSObject {
    let nonce: String
    private let expectedProcessID: Int32
    private(set) var reply: SingleInstancePolicy.Reply?

    init(nonce: String, expectedProcessID: Int32) {
        self.nonce = nonce
        self.expectedProcessID = expectedProcessID
    }

    @objc func receive(_ notification: Notification) {
        guard let payload = notification.object as? String,
            let reply = SingleInstancePolicy.Reply(payload: payload),
            reply.nonce == nonce, reply.processID == expectedProcessID
        else { return }
        self.reply = reply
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
    static let executableName = "GanchoMenuBarHelper"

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
                where app.executableURL?.lastPathComponent == executableName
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
        GanchoRuntime.model?.presentLaunchWindows()

        #if DEBUG
            Task { @MainActor in
                guard let backup = await BackupRestoreUITestFixture.requestedBackup() else {
                    return
                }
                if CommandLine.arguments.contains("-show-migration-importer") {
                    // The question has to arrive while the importer is open.
                    try? await Task.sleep(for: .seconds(3))
                }
                GanchoRuntime.model?.restoreBackup(from: backup)
            }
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
            if !model.hasSeenWelcome {
                model.welcomeWindow.show(model: model)
            } else {
                model.panel.show(model: model)
            }
            return false
        }
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let commands = MenuBarRecoveryPolicy.dockMenuCommands(
            inDockFallback: GanchoRuntime.menuBarLifecycleGuard.isInDockFallback)
        guard !commands.isEmpty else { return nil }
        let menu = NSMenu()
        for command in commands {
            switch command {
            case .showMenuBarIcon:
                let item = NSMenuItem(
                    title: AppLanguage.localizedString("Show Menu-Bar Icon"),
                    action: #selector(showMenuBarIcon), keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            }
        }
        return menu
    }

    @objc private func showMenuBarIcon() {
        GanchoRuntime.menuBarLifecycleGuard.retryMenuBarPlacement()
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
                    guard let delay = GanchoRuntime.menuBarAffordanceRestoreDelayForUITests
                    else { return }
                    try? await Task.sleep(for: .seconds(delay))
                    GanchoRuntime.statusItem.reattach()
                }
            }
        #endif
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.logger.notice("Gancho terminating")
        #if DEBUG
            DistributedNotificationCenter.default().removeObserver(self)
        #endif
        GanchoRuntime.model?.copier.clearSecretBeforeQuitting()
        GanchoRuntime.model?.commitDeletionsBeforeQuitting()
        GanchoRuntime.model?.stopStoreKeyBroker()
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
            AppLanguage.localizedString("Sync"),
            AppLanguage.localizedString(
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
