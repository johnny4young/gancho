import AppKit
import GanchoAppCore
import OSLog

/// Keeps Gancho visible and privacy-safe when macOS hides the menu-bar icon.
///
/// Instead of terminating the process (or silently recording without an icon),
/// losing menu-bar placement pauses capture and moves Gancho into the Dock
/// (`.regular` activation policy). When the icon returns, Gancho returns to
/// `.accessory` and resumes capture if it paused it for this reason.
@MainActor
final class GanchoMenuBarLifecycleGuard {
    private static let noticeVersionKey = "menu-bar-unavailable-notice-version"
    private static let startupGraceDelay: TimeInterval = 3
    private static let retryProbeDelay: Duration = .milliseconds(750)
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.johnny4young.gancho",
        category: "menubar")

    private var watchdog: MenuBarAffordanceWatchdog?
    private weak var statusItemController: StatusItemController?
    private weak var model: AppModel?
    private var keepsRegularActivationForUITests = false
    private var suppressNoticeForTests = false
    private var noticeTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var observers: [(NotificationCenter, any NSObjectProtocol)] = []

    private(set) var isInDockFallback = false

    func monitor(
        statusItem controller: StatusItemController,
        model: AppModel,
        keepsRegularActivationForUITests: Bool,
        suppressNoticeForTests: Bool
    ) {
        stop()
        statusItemController = controller
        self.model = model
        self.keepsRegularActivationForUITests = keepsRegularActivationForUITests
        self.suppressNoticeForTests = suppressNoticeForTests

        controller.onAffordanceChange = { [weak self] in
            self?.watchdog?.affordanceMayHaveChanged()
        }
        observeMenuBarRebuilds()

        let watchdog = MenuBarAffordanceWatchdog(
            isPresent: { [weak controller] in controller?.hasVisibleAffordance == true },
            onLost: { [weak self] in self?.enterDockFallback() },
            onRestored: { [weak self] in self?.exitDockFallback() },
            initialDelay: Self.startupGraceDelay)
        self.watchdog = watchdog
        watchdog.start()
    }

    func stop() {
        noticeTask?.cancel()
        noticeTask = nil
        retryTask?.cancel()
        retryTask = nil
        watchdog?.stop()
        watchdog = nil
        isInDockFallback = false
        statusItemController?.onAffordanceChange = nil
        statusItemController = nil
        model = nil
        for (center, observer) in observers { center.removeObserver(observer) }
        observers = []
    }

    /// The Dock menu's one-shot way out: Control Center reliably hosts an
    /// accessory app's item, so re-create it there and return to the Dock if
    /// it still isn't placed one event delay later.
    func retryMenuBarPlacement() {
        guard isInDockFallback, retryTask == nil, let controller = statusItemController else {
            return
        }
        Self.logger.notice("Retrying menu-bar placement from the Dock menu")
        if !keepsRegularActivationForUITests {
            NSApp.setActivationPolicy(.accessory)
        }
        controller.reattach()
        retryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: Self.retryProbeDelay)
            } catch {
                return
            }
            guard let self else { return }
            retryTask = nil
            // The watchdog may have seen the icon return first.
            guard isInDockFallback else { return }
            let placed = statusItemController?.hasVisibleAffordance == true
            switch MenuBarRecoveryPolicy.outcome(placedAfterProbe: placed) {
            case .exitFallback:
                // Through the watchdog, so it reports the next loss too.
                watchdog?.checkNow()
            case .returnToDock:
                Self.logger.notice("Menu-bar icon still unavailable; staying in the Dock")
                NSApp.setActivationPolicy(.regular)
            }
        }
    }

    private func enterDockFallback() {
        guard !isInDockFallback else { return }
        isInDockFallback = true
        Self.logger.error("Menu-bar icon unavailable; pausing capture and falling back to Dock")

        model?.pauseCaptureForMenuBarUnavailable()
        model?.diagnostics.record(
            String(localized: "Menu bar"),
            String(
                localized:
                    "Menu-bar icon unavailable; paused capture and moved Gancho to the Dock."))
        NSApp.setActivationPolicy(.regular)
        noticeTask?.cancel()
        noticeTask = Task { @MainActor [weak self] in
            // Yield so the watchdog finishes re-arming and WindowServer settles
            // the `.regular` activation policy before presenting the modal alert.
            await Task.yield()
            guard let self, !Task.isCancelled, isInDockFallback else { return }
            presentMenuBarUnavailableNoticeIfNeeded()
        }
    }

    private func exitDockFallback() {
        guard isInDockFallback else { return }
        isInDockFallback = false
        noticeTask?.cancel()
        noticeTask = nil
        Self.logger.notice("Menu-bar icon restored; returning to accessory mode")

        if !keepsRegularActivationForUITests {
            NSApp.setActivationPolicy(.accessory)
        }
        model?.resumeCaptureIfPausedForMenuBarUnavailable()
    }

    private func presentMenuBarUnavailableNoticeIfNeeded() {
        guard let model else { return }
        let version =
            Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let lastShown = model.defaults.string(forKey: Self.noticeVersionKey)
        guard
            MenuBarNoticePolicy.shouldShowNotice(
                lastShownVersion: lastShown,
                currentVersion: version,
                suppressForTests: suppressNoticeForTests)
        else { return }
        model.defaults.set(version ?? "", forKey: Self.noticeVersionKey)

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Gancho Can’t Show Its Menu-Bar Icon")
        alert.informativeText = String(
            localized: """
                macOS is hiding Gancho’s menu-bar icon. Clipboard capture is paused and \
                Gancho stays in the Dock until the icon returns.
                """
        )
        alert.addButton(withTitle: String(localized: "Open Menu Bar Settings"))
        alert.addButton(withTitle: String(localized: "OK"))
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn,
            let url = URL(
                string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension")
        {
            NSWorkspace.shared.open(url)
        }
    }

    private func observeMenuBarRebuilds() {
        let app = NotificationCenter.default
        let workspace = NSWorkspace.shared.notificationCenter
        let events: [(NotificationCenter, Notification.Name, Bool)] = [
            (app, NSApplication.didChangeScreenParametersNotification, true),
            (app, NSWindow.didChangeOcclusionStateNotification, false),
            (workspace, NSWorkspace.activeSpaceDidChangeNotification, false),
            (workspace, NSWorkspace.screensDidWakeNotification, true),
            (workspace, NSWorkspace.didWakeNotification, true)
        ]
        for (center, name, shouldNudgeVisibility) in events {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    if shouldNudgeVisibility {
                        self?.statusItemController?.restoreVisibilityIfNeeded()
                    }
                    self?.watchdog?.affordanceMayHaveChanged()
                }
            }
            observers.append((center, observer))
        }
    }
}
