import AppKit
import Foundation
import GanchoDesign
import GanchoKit

/// Shared command metadata for Gancho's menu-bar menu.
enum GanchoMenuBarCommand: String, CaseIterable {
    case copyScreenText
    case library
    case openPanel
    case toggleCapture
    case togglePrivateMode
    case ignoreNextCopy
    case settings
    case welcome
    case privacyCenter
    case wrapped
    case keyboardShortcuts
    case fixClipboardAccess
    case quit

    /// Hug the template hook (~18 pt) plus system padding instead of a fixed slot.
    static let statusItemLength = NSStatusItem.variableLength

    #if DEBUG
        /// Nonce-validated command channel used by UI tests to invoke menu
        /// commands without brittle pointer clicks on the status bar.
        var distributedNotificationName: Notification.Name {
            Notification.Name("com.johnny4young.gancho.menu-bar-command.\(rawValue)")
        }

        static func command(
            forDistributedNotification name: Notification.Name
        ) -> GanchoMenuBarCommand? {
            allCases.first { $0.distributedNotificationName == name }
        }
    #endif

    var title: String {
        switch self {
        case .copyScreenText: AppLanguage.localizedString("Copy text from screen")
        case .library: AppLanguage.localizedString("Library")
        case .openPanel: AppLanguage.localizedString("Open panel")
        case .toggleCapture: AppLanguage.localizedString("Pause or resume capture")
        case .togglePrivateMode: AppLanguage.localizedString("Private mode")
        case .ignoreNextCopy: AppLanguage.localizedString("Ignore next copy")
        case .settings: AppLanguage.localizedString("Settings…")
        case .welcome: AppLanguage.localizedString("Welcome to Gancho")
        case .privacyCenter: AppLanguage.localizedString("Privacy Center")
        case .wrapped: AppLanguage.localizedString("My Clipboard, Wrapped…")
        case .keyboardShortcuts: AppLanguage.localizedString("Keyboard shortcuts")
        case .fixClipboardAccess: AppLanguage.localizedString("Fix clipboard access…")
        case .quit: AppLanguage.localizedString("Quit Gancho")
        }
    }

    /// Leading SF Symbol for the row, matching the design's menu icons.
    var iconSymbol: String {
        switch self {
        case .copyScreenText: "text.viewfinder"
        case .library: "books.vertical"
        case .openPanel: "macwindow"
        case .toggleCapture: "pause"
        case .togglePrivateMode: "eye.slash"
        case .ignoreNextCopy: "minus.circle"
        case .settings: "gearshape"
        case .welcome: "hand.wave"
        case .privacyCenter: "lock.shield"
        case .wrapped: "gift"
        case .keyboardShortcuts: "keyboard"
        case .fixClipboardAccess: "exclamationmark.triangle"
        case .quit: "power"
        }
    }

    var accessibilityIdentifier: String { "menu-bar-command-\(rawValue)" }

    var accessibilityLabel: String {
        switch self {
        case .copyScreenText: AppLanguage.localizedString("Copy text from screen")
        case .library: AppLanguage.localizedString("Open clipboard library")
        case .openPanel: AppLanguage.localizedString("Open clipboard panel")
        case .toggleCapture: AppLanguage.localizedString("Pause or resume clipboard capture")
        case .togglePrivateMode: AppLanguage.localizedString("Toggle private mode")
        case .ignoreNextCopy: AppLanguage.localizedString("Ignore the next clipboard copy")
        case .settings: AppLanguage.localizedString("Open settings")
        case .welcome: AppLanguage.localizedString("Open welcome")
        case .privacyCenter: AppLanguage.localizedString("Open privacy center")
        case .wrapped: AppLanguage.localizedString("Export clipboard wrapped")
        case .keyboardShortcuts: AppLanguage.localizedString("Open keyboard shortcuts")
        case .fixClipboardAccess: AppLanguage.localizedString("Open clipboard access settings")
        case .quit: AppLanguage.localizedString("Quit Gancho")
        }
    }

    /// Fixed key equivalents only; Open panel binds the recorded panel shortcut.
    var keyEquivalent: String {
        switch self {
        case .settings: ","
        case .quit: "q"
        case .openPanel, .copyScreenText, .library, .toggleCapture, .togglePrivateMode,
            .ignoreNextCopy, .welcome, .privacyCenter, .wrapped, .keyboardShortcuts,
            .fixClipboardAccess:
            ""
        }
    }

    var modifiers: NSEvent.ModifierFlags {
        switch self {
        case .settings, .quit: [.command]
        case .openPanel, .copyScreenText, .library, .toggleCapture, .togglePrivateMode,
            .ignoreNextCopy, .welcome, .privacyCenter, .wrapped, .keyboardShortcuts,
            .fixClipboardAccess:
            []
        }
    }

    func title(captureIsRunning: Bool?) -> String {
        guard self == .toggleCapture, let captureIsRunning else {
            return title
        }
        return captureIsRunning
            ? AppLanguage.localizedString("Pause capture")
            : AppLanguage.localizedString("Resume capture")
    }

    /// The toggle shows the action it will run, so a paused monitor offers play.
    func iconSymbol(captureIsRunning: Bool) -> String {
        self == .toggleCapture && !captureIsRunning ? "play" : iconSymbol
    }
}

extension MenuBarClick {
    init(event: NSEvent?) {
        let flags = event?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
        self.init(option: flags.contains(.option), shift: flags.contains(.shift))
    }

    /// The command a modifier click runs; nil opens the menu.
    var command: GanchoMenuBarCommand? {
        switch self {
        case .openMenu: nil
        case .toggleCapture: .toggleCapture
        case .ignoreNextCopy: .ignoreNextCopy
        }
    }
}
