import AppKit
import GanchoAppCore
import GanchoDesign
import GanchoKit
import KeyboardShortcuts
import SwiftUI

/// The status item's menu as a mini-panel: the capture state, five recent clips
/// with their tiles (⌘1–5, ⌥ pastes plain), the paste stack and the commands.
@MainActor
final class MenuBarMenu: NSObject, NSMenuDelegate {
    private static let tileSide: CGFloat = 18
    private static let titleLimit = 46
    private static let tileCacheLimit = 32

    private struct TileKey: Hashable {
        let id: UUID
        let contentHash: String
        let kind: ClipContentKind
        let masked: Bool
        let dark: Bool
        let scale: CGFloat
        let hasThumbnail: Bool
    }

    let menu = NSMenu()
    private weak var model: AppModel?
    private var pausedPanelShortcuts: [KeyboardShortcuts.Name] = []
    private var tiles: [TileKey: NSImage] = [:]
    var onOpen: () -> Void = {}
    var onClose: () -> Void = {}

    init(model: AppModel) {
        self.model = model
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuild()
    }

    /// While the menu tracks, a panel or Quick Paste hotkey press would be
    /// buffered and open its surface again on close.
    func menuWillOpen(_ menu: NSMenu) {
        pausedPanelShortcuts = [.togglePanel, .quickPaste].filter {
            KeyboardShortcuts.isEnabled(for: $0)
        }
        KeyboardShortcuts.disable(pausedPanelShortcuts)
        model?.acknowledgeAgentRead()
        onOpen()
    }

    func menuDidClose(_ menu: NSMenu) {
        KeyboardShortcuts.enable(pausedPanelShortcuts)
        pausedPanelShortcuts = []
        onClose()
    }

    private func rebuild() {
        menu.removeAllItems()
        guard let model else { return }
        model.refreshPasteTarget()
        let plan = MenuBarMenuPlan(
            recents: model.recentItems,
            stack: model.pasteStackWaiting,
            previewsHidden: model.previewsHidden,
            accessDenied: model.monitorStatus == .deniedByPrivacySettings)
        for entry in plan.entries {
            switch entry {
            case .header: menu.addItem(header(model))
            case .recentsLabel: menu.addItem(recentsLabel())
            case .recent(let recent):
                let image = tile(for: recent, model: model)
                menu.addItem(recentItem(recent, image: image, plain: false))
                menu.addItem(recentItem(recent, image: image, plain: true))
            case .noRecents:
                let item = NSMenuItem(
                    title: AppLanguage.localizedString("Copy something — it will appear here."),
                    action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            case .stack(let stack): menu.addItem(stackItem(stack, model: model))
            case .command(let command):
                menu.addItem(commandItem(GanchoMenuBarCommand(command), model: model))
            case .separator: menu.addItem(.separator())
            }
        }
    }

    // MARK: Rows

    /// "Capturing · 128 clips · Keynote in front", with the state's dot.
    private func header(_ model: AppModel) -> NSMenuItem {
        let bundle = AppLanguage.current.localizedBundle(in: .main)
        let chip = model.captureChip(frontApp: model.pasteTarget.appName)
        var parts = [Self.stateTitle(chip)]
        if let count = model.menuBarClipCount {
            parts.append(String(localized: "\(count) clips", bundle: bundle))
        }
        if case .capturing(let app?) = chip {
            parts.append(String(localized: "\(app) in front", bundle: bundle))
        }
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.attributedTitle = NSAttributedString(
            string: parts.joined(separator: " · "),
            attributes: [.font: NSFont.menuFont(ofSize: 0).bold])
        item.image = MenuBarGlyph.stateDot(for: Self.dotState(chip))
        item.isEnabled = false
        item.setAccessibilityIdentifier("menu-bar-header")
        return item
    }

    private func recentsLabel() -> NSMenuItem {
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.attributedTitle = NSAttributedString(
            string: AppLanguage.localizedString("Recent · click pastes · ⌥ pastes plain")
                .uppercased(with: AppLanguage.current.resolvedLocale),
            attributes: [
                .font: GanchoType.nsFont(.data, size: 9.5, weight: .medium)
                    ?? .monospacedSystemFont(ofSize: 9.5, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor, .kern: 0.6
            ])
        item.isEnabled = false
        return item
    }

    /// The plain twin is an alternate: it replaces its row while ⌥ is held.
    private func recentItem(
        _ recent: MenuBarMenuPlan.Recent, image: NSImage?, plain: Bool
    ) -> NSMenuItem {
        let item = NSMenuItem(
            title: Self.title(for: recent.clip, masked: recent.masked),
            action: #selector(pasteRecent(_:)), keyEquivalent: "\(recent.number)")
        item.keyEquivalentModifierMask = plain ? [.command, .option] : [.command]
        item.isAlternate = plain
        item.target = self
        item.representedObject = RecentPaste(clip: recent.clip, plain: plain)
        item.image = image
        item.setAccessibilityIdentifier(
            plain ? "menu-bar-recent-plain-\(recent.number)" : "menu-bar-recent-\(recent.number)")
        return item
    }

    private func stackItem(_ stack: MenuBarMenuPlan.Stack, model: AppModel) -> NSMenuItem {
        let bundle = AppLanguage.current.localizedBundle(in: .main)
        let item = NSMenuItem(
            title: "", action: #selector(pasteNextFromStack), keyEquivalent: "")
        item.target = self
        let title = NSMutableAttributedString(
            string: String(localized: "Paste stack · \(stack.waiting) waiting", bundle: bundle)
                + "\n",
            attributes: [.font: NSFont.menuFont(ofSize: 0)])
        title.append(
            NSAttributedString(
                string: String(
                    localized: "next: \(Self.title(for: stack.next, masked: stack.nextMasked))",
                    bundle: bundle),
                attributes: [
                    .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]))
        item.attributedTitle = title
        item.setShortcut(for: .pasteFromStack)
        item.image = NSImage(
            systemSymbolName: "square.stack.3d.up", accessibilityDescription: nil)
        item.setAccessibilityIdentifier("menu-bar-paste-stack")
        return item
    }

    private func commandItem(_ command: GanchoMenuBarCommand, model: AppModel) -> NSMenuItem {
        let captureIsRunning =
            model.monitorStatus == .running || model.monitorStatus == .waitingForSystemConsent
        let item = NSMenuItem(
            title: command.title(captureIsRunning: captureIsRunning),
            action: #selector(performCommand(_:)), keyEquivalent: command.keyEquivalent)
        item.target = self
        item.keyEquivalentModifierMask = command.modifiers
        switch command {
        case .openPanel:
            item.setShortcut(for: .togglePanel)
            #if DEBUG
                if CommandLine.arguments.contains("-diagnose-menu-shortcut-for-ui-test") {
                    item.setAccessibilityValue(
                        "menu-shortcut:\(item.keyEquivalent):\(item.keyEquivalentModifierMask.rawValue)"
                    )
                }
            #endif
        case .copyScreenText:
            item.setShortcut(for: .copyScreenText)
            item.isEnabled = model.canCopyScreenText
        case .togglePrivateMode:
            item.setShortcut(for: .togglePrivateMode)
            item.state = model.preferences.isPrivateModePaused ? .on : .off
        default: break
        }
        item.representedObject = command.rawValue
        item.image = NSImage(
            systemSymbolName: command.iconSymbol(captureIsRunning: captureIsRunning),
            accessibilityDescription: nil)
        item.setAccessibilityIdentifier(command.accessibilityIdentifier)
        item.setAccessibilityLabel(command.accessibilityLabel)
        return item
    }

    // MARK: Actions

    private struct RecentPaste {
        let clip: ClipItem
        let plain: Bool
    }

    @objc private func pasteRecent(_ sender: NSMenuItem) {
        guard let paste = sender.representedObject as? RecentPaste else { return }
        model?.paste(paste.clip, asPlainText: paste.plain)
    }

    @objc private func pasteNextFromStack() {
        model?.pasteNextFromStack()
    }

    @objc private func performCommand(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
            let command = GanchoMenuBarCommand(rawValue: rawValue), let model
        else { return }
        command.perform(on: model)
    }

    // MARK: Presentation

    /// The clip's headline, cut short; a masked clip shows only its kind.
    private static func title(for clip: ClipItem, masked: Bool) -> String {
        guard !masked else {
            let kind = clip.kind.localizedName
            return String(
                localized: "\(kind) · masked",
                bundle: AppLanguage.current.localizedBundle(in: .main))
        }
        let headline = ClipRowContent(item: clip).headline.withoutLinkQuery.line
        let line = headline.isEmpty ? clip.kind.localizedName : headline
        return line.count > titleLimit ? String(line.prefix(titleLimit - 1)) + "…" : line
    }

    /// The row's tile as an image. A protected clip's ring is drawn as it
    /// stands, so only tiles without a lifetime are cached.
    private func tile(for recent: MenuBarMenuPlan.Recent, model: AppModel) -> NSImage? {
        let clip = recent.clip
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let hidden = model.previewsHidden
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let thumbnail = recent.masked ? nil : model.thumbnails.cached(for: clip)
        let key = TileKey(
            id: clip.id, contentHash: clip.contentHash, kind: clip.kind, masked: recent.masked,
            dark: isDark, scale: scale, hasThumbnail: thumbnail != nil)
        if clip.expiresAt == nil, let cached = tiles[key] { return cached }
        let renderer = ImageRenderer(
            content: ClipTile(
                item: clip, size: Self.tileSide, previewsHidden: hidden, thumbnail: thumbnail
            )
            .environment(\.colorScheme, isDark ? .dark : .light))
        renderer.scale = scale
        let image = renderer.nsImage
        if clip.expiresAt == nil, let image {
            if tiles.count >= Self.tileCacheLimit { tiles.removeAll() }
            tiles[key] = image
        }
        return image
    }

    static func stateTitle(_ chip: PanelCaptureChip) -> String {
        switch chip {
        case .capturing: AppLanguage.localizedString("Capturing")
        case .privateMode(let end?):
            String(
                localized:
                    "Private mode · \(PanelCaptureChip.minutesLeft(until: end, now: .now)) min left",
                bundle: AppLanguage.current.localizedBundle(in: .main)
            )
        case .privateMode: AppLanguage.localizedString("Private mode")
        case .paused(.screenShare): AppLanguage.localizedString("Paused · screen sharing")
        case .paused(.screenLock): AppLanguage.localizedString("Paused · screen locked")
        case .paused(.user): AppLanguage.localizedString("Paused")
        case .denied: AppLanguage.localizedString("Access denied")
        case .waitingForConsent: AppLanguage.localizedString("Waiting for macOS")
        }
    }

    /// SwiftUI twin of ``stateTitle(_:)`` so views update live with `\.locale`.
    static func stateTitleText(_ chip: PanelCaptureChip) -> Text {
        switch chip {
        case .capturing: Text("Capturing")
        case .privateMode(let end?):
            Text("Private mode · \(PanelCaptureChip.minutesLeft(until: end, now: .now)) min left")
        case .privateMode: Text("Private mode")
        case .paused(.screenShare): Text("Paused · screen sharing")
        case .paused(.screenLock): Text("Paused · screen locked")
        case .paused(.user): Text("Paused")
        case .denied: Text("Access denied")
        case .waitingForConsent: Text("Waiting for macOS")
        }
    }

    /// The header dot follows the header's own state.
    private static func dotState(_ chip: PanelCaptureChip) -> MenuBarBadge? {
        switch chip {
        case .capturing: nil
        case .privateMode: .privateMode
        case .paused: .paused
        case .denied: .denied
        case .waitingForConsent: .paused
        }
    }
}

extension GanchoMenuBarCommand {
    private static let byPlan: [MenuBarMenuPlan.Command: GanchoMenuBarCommand] = [
        .openPanel: .openPanel,
        .library: .library,
        .copyScreenText: .copyScreenText,
        .toggleCapture: .toggleCapture,
        .togglePrivateMode: .togglePrivateMode,
        .ignoreNextCopy: .ignoreNextCopy,
        .settings: .settings,
        .privacyCenter: .privacyCenter,
        .welcome: .welcome,
        .wrapped: .wrapped,
        .keyboardShortcuts: .keyboardShortcuts,
        .fixClipboardAccess: .fixClipboardAccess,
        .quit: .quit
    ]

    init(_ command: MenuBarMenuPlan.Command) {
        guard let mapped = Self.byPlan[command] else {
            preconditionFailure("Unmapped menu-bar command: \(command)")
        }
        self = mapped
    }
}

extension NSFont {
    fileprivate var bold: NSFont {
        NSFontManager.shared.convert(self, toHaveTrait: .boldFontMask)
    }
}

extension ClipRowContent.Headline {
    /// The headline as one plain line: a link reads host first, without its scheme.
    var line: String {
        switch self {
        case .text(let text), .value(let text), .code(let text): text
        case .link(let host, let path): host + (path ?? "")
        case .path(let parent, let filename):
            ClipPathParts(parent: parent, filename: filename).fullPath
        case .kindName(let kind): kind.localizedName
        }
    }
}

extension ClipContentKind {
    /// The kind's name as the app's catalog spells it: what a masked clip shows.
    var localizedName: String {
        AppLanguage.localizedString(rawValue)
    }
}
