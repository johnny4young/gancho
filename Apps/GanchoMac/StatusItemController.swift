import AppKit
import ClipboardCore
import GanchoAppCore
import GanchoDesign
import GanchoKit
import Observation

/// Owns Gancho's single-process AppKit `NSStatusItem`.
///
/// SwiftUI `MenuBarExtra` is intentionally not used: on macOS 26/27 a Control
/// Center-hidden `MenuBarExtra` scene can silently terminate an accessory app.
/// A direct `NSStatusItem` with `behavior = []`, a stable autosave name, and
/// bounded post-attach visibility repair keeps the icon inside the main app.
@MainActor
final class StatusItemController: NSObject {
    private static let autosaveName = "GanchoPrimaryStatusItem"
    private static let visibilityAutosaveNames: [String] = [
        autosaveName,
        "GanchoStatusItem",
        "gancho-status-item",
        "Item-0",
        "Item-1",
        "Item-2"
    ]
    private static let visibilityRepairDelays: [Duration] = [
        .milliseconds(100),
        .milliseconds(500)
    ]

    private weak var model: AppModel?
    private var statusItem: NSStatusItem?
    private var menu: MenuBarMenu?
    private var visibilityObservation: NSKeyValueObservation?
    private var visibilityRepairTask: Task<Void, Never>?
    private var isObservingStatus = false
    private var languageObserver: NSObjectProtocol?
    private var lastLanguage = AppLanguage.current

    /// Called when either input of `hasVisibleAffordance` may have changed.
    var onAffordanceChange: (() -> Void)?

    /// Whether Control Center is hosting this item in a real menu bar.
    var hasVisibleAffordance: Bool {
        guard let statusItem else { return false }
        return MenuBarPlacement.isPlaced(
            isVisible: statusItem.isVisible,
            buttonWindowFrame: statusItem.button?.window?.frame)
    }

    func detach() {
        visibilityRepairTask?.cancel()
        visibilityRepairTask = nil
        if let languageObserver {
            NotificationCenter.default.removeObserver(languageObserver)
            self.languageObserver = nil
        }
        guard let statusItem else { return }
        visibilityObservation = nil
        NSStatusBar.system.removeStatusItem(statusItem)
        self.statusItem = nil
        onAffordanceChange?()
    }

    func attach(model: AppModel, menu: MenuBarMenu) {
        guard statusItem == nil else { return }

        self.model = model
        self.menu = menu

        repairHiddenStatusItemVisibilityDefaults()

        let item = NSStatusBar.system.statusItem(
            withLength: GanchoMenuBarCommand.statusItemLength)
        item.autosaveName = Self.autosaveName
        // Keep the process alive if macOS hides or removes the item; the
        // lifecycle guard pauses capture and surfaces Gancho in the Dock.
        item.behavior = []
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item

        updateStatusPresentation()
        restoreVisibility()
        // The chain renews itself for the controller's life; a re-attach must not add another.
        if !isObservingStatus {
            isObservingStatus = true
            observeStatus()
        }
        if languageObserver == nil {
            lastLanguage = AppLanguage.current
            // No `queue: .main`: a background defaults write would wait for main.
            languageObserver = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification, object: nil, queue: nil
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    let current = AppLanguage.current
                    guard current != self.lastLanguage else { return }
                    self.lastLanguage = current
                    self.updateStatusPresentation()
                }
            }
        }
        observeAffordance(of: item)
        scheduleVisibilityRepair()
    }

    /// Re-creates the item so Control Center hosts it again.
    func reattach() {
        guard let model, let menu else { return }
        detach()
        attach(model: model, menu: menu)
    }

    /// Reasserts visibility if AppKit or Control Center flips `isVisible` off
    /// while the item is still attached.
    func restoreVisibilityIfNeeded() {
        guard let statusItem, !statusItem.isVisible else { return }
        restoreVisibility()
    }

    private func restoreVisibility() {
        guard let statusItem else { return }
        repairHiddenStatusItemVisibilityDefaults()
        statusItem.length = GanchoMenuBarCommand.statusItemLength
        statusItem.isVisible = true
    }

    /// Control Center can apply hosted scene state asynchronously after `attach()`.
    private func scheduleVisibilityRepair() {
        visibilityRepairTask?.cancel()
        visibilityRepairTask = Task { [weak self] in
            for delay in Self.visibilityRepairDelays {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, statusItem != nil else { return }
                if !hasVisibleAffordance {
                    restoreVisibility()
                }
            }
        }
    }

    /// `isVisible` is key-value observable; the button losing its window
    /// reaches only a view inside it.
    private func observeAffordance(of item: NSStatusItem) {
        visibilityObservation = Self.observeVisibility(of: item) { [weak self] in
            self?.onAffordanceChange?()
        }
        item.button?.addSubview(
            WindowChangeSentinel { [weak self] in self?.onAffordanceChange?() })
    }

    /// Nonisolated, so the observer never asserts which thread KVO calls it on.
    nonisolated private static func observeVisibility(
        of item: NSStatusItem, _ onChange: @escaping @MainActor @Sendable () -> Void
    ) -> NSKeyValueObservation {
        item.observe(\.isVisible) { _, _ in
            Task { @MainActor in onChange() }
        }
    }

    private func repairHiddenStatusItemVisibilityDefaults() {
        let defaults = UserDefaults.standard
        for autosaveName in Self.visibilityAutosaveNames {
            defaults.set(true, forKey: "NSStatusItem VisibleCC \(autosaveName)")
            defaults.set(true, forKey: "NSStatusItem Visible \(autosaveName)")
        }
        defaults.synchronize()
    }

    @objc private func statusItemClicked() {
        guard let model, let statusItem, let button = statusItem.button else { return }
        let click = MenuBarClick(event: NSApp.currentEvent)
        if let command = click.command {
            command.perform(on: model)
            updateStatusPresentation()
        } else {
            guard let menu else { return }
            menu.onOpen = { [weak self] in self?.updateStatusPresentation() }
            menu.onClose = { [weak self] in self?.updateStatusPresentation() }
            // Attached only for this click, so a plain click still reaches here.
            statusItem.menu = menu.menu
            button.performClick(nil)
            statusItem.menu = nil
        }
    }

    private func observeStatus() {
        guard let model else { return }
        withObservationTracking {
            _ = model.menuBarBadge
            _ = model.menuBarAccessibilityLabel
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.updateStatusPresentation()
                self?.observeStatus()
            }
        }
    }

    private func updateStatusPresentation() {
        guard let statusItem, let button = statusItem.button, let model else { return }

        MenuBarGlyph.apply(badge: model.menuBarBadge, to: button)
        button.toolTip = model.menuBarAccessibilityLabel
        button.setAccessibilityLabel(model.menuBarAccessibilityLabel)
        #if DEBUG
            if let badge = model.menuBarBadge {
                button.setAccessibilityValue("badge:\(badge.bridgeValue)")
            } else {
                button.setAccessibilityValue("badge:none")
            }
            if CommandLine.arguments.contains("-diagnose-global-shortcut-for-ui-test") {
                button.setAccessibilityValue(
                    GlobalShortcutDiagnostics.panelRegistrationAccessibilityValue)
            }
        #endif

        #if DEBUG
            logResolvedPlacement(of: button)
        #endif
    }

    #if DEBUG
        private func logResolvedPlacement(of button: NSStatusBarButton) {
            guard let frame = button.window?.frame else {
                print("status-item: no host window yet")
                return
            }
            if let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }) {
                print("status-item: on \(screen.localizedName) at \(NSStringFromRect(frame))")
            } else {
                print("status-item: WARNING resolved off-screen at \(NSStringFromRect(frame))")
            }
        }
    #endif
}

extension MonitorStatus {
    /// The status item's spoken capture state.
    var menuBarLabel: String {
        switch self {
        case .running: AppLanguage.localizedString("Gancho: capturing")
        case .pausedByUser: AppLanguage.localizedString("Gancho: private mode")
        case .pausedByScreenShare: AppLanguage.localizedString("Gancho: paused while sharing")
        case .stopped, .pausedByScreenLock: AppLanguage.localizedString("Gancho: paused")
        case .deniedByPrivacySettings:
            AppLanguage.localizedString("Gancho: pasteboard access denied")
        case .waitingForSystemConsent:
            AppLanguage.localizedString("Gancho: waiting for clipboard permission")
        }
    }
}
