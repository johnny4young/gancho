import AppKit
import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// Owns the persistent floating `DetachedPeekPanel` windows keyed by clip id.
/// Separate from `PanelController` so quick-panel invocations never hide or disturb
/// detached windows, and detached pastes return key focus without closing them.
@MainActor
final class DetachedPeekWindowController: NSObject, NSWindowDelegate {
    private static let defaultContentSize = NSSize(width: 460, height: 540)
    private static let minimumContentSize = NSSize(width: 340, height: 360)

    let coordinator: DetachedPeekCoordinator
    private var panels: [UUID: DetachedPeekPanel] = [:]
    private weak var model: AppModel?

    init(defaults: UserDefaults) {
        self.coordinator = DetachedPeekCoordinator(defaults: defaults)
        super.init()
    }

    func attach(model: AppModel) {
        self.model = model
    }

    func isDetached(_ clipID: UUID) -> Bool {
        coordinator.isDetached(clipID)
    }

    func open(
        item: ClipItem,
        text: String,
        isTextEditable: Bool,
        seed: DetachedPeekTransformSeed = DetachedPeekTransformSeed(),
        model: AppModel
    ) {
        self.model = model
        guard !model.pendingDeletionIDs.contains(item.id),
            item.expiresAt.map({ $0 > .now }) ?? true
        else { return }
        let outcome = coordinator.detach(item, seed: seed, previewsHidden: model.previewsHidden)
        switch outcome {
        case .blocked:
            if ClipSafePresentation.requiresMasking(item) {
                close(clipID: item.id)
            }
            return
        case .focusedExisting(let state):
            model.panel.hide()
            if let existing = panels[state.clipID] {
                existing.title = AppLanguage.localizedString("Clip Peek")
                applyWindowLevel(to: existing, pinnedOnTop: state.isPinnedOnTop)
                if existing.isMiniaturized { existing.deminiaturize(nil) }
                orderPanelFront(existing)
            } else {
                createAndShowPanel(
                    state: state, item: item, text: text,
                    isTextEditable: isTextEditable, model: model)
            }
        case .opened(let state):
            model.panel.hide()
            createAndShowPanel(
                state: state, item: item, text: text,
                isTextEditable: isTextEditable, model: model)
        }
    }

    func setEscapeCloseAllowed(_ allowed: Bool, for clipID: UUID) {
        panels[clipID]?.allowsEscapeClose = allowed
    }

    /// ⌘W follows Esc: an inline edit, open menu, picker or sheet keeps the window.
    func closeFromKeyboard(clipID: UUID) {
        guard panels[clipID]?.canCloseFromKeyboard ?? true else { return }
        close(clipID: clipID)
    }

    func togglePinnedOnTop(for clipID: UUID) {
        guard let pinned = coordinator.togglePinnedOnTop(for: clipID) else { return }
        if let panel = panels[clipID] {
            applyWindowLevel(to: panel, pinnedOnTop: pinned)
            // Dropping to the normal level must not sink it under the active app.
            panel.orderFrontRegardless()
        }
    }

    func close(clipID: UUID) {
        if let panel = panels[clipID] {
            panel.close()
        } else {
            coordinator.close(clipID: clipID)
        }
    }

    /// Hands key focus back to the frontmost target app before posting ⌘V,
    /// keeping every detached floating window open and visible.
    func yieldKeyFocusIfNeeded() {
        let keyPanels = panels.values.filter(\.isKeyWindow)
        guard !keyPanels.isEmpty else { return }
        if !Self.isUITestLaunch {
            for panel in keyPanels {
                // Dropping and re-ordering without makeKey resigns key status on a
                // nonactivating panel so synthetic ⌘V lands in the target app.
                panel.orderOut(nil)
                panel.orderFront(nil)
            }
        }
        guard let frontmost = NSWorkspace.shared.frontmostApplication,
            frontmost.bundleIdentifier != Bundle.main.bundleIdentifier
        else { return }
        frontmost.activate()
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? DetachedPeekPanel else { return }
        let clipID = panel.clipID
        panel.delegate = nil
        panels.removeValue(forKey: clipID)
        coordinator.close(clipID: clipID)
        Task { @MainActor in
            panel.contentViewController = nil
        }
    }

    // MARK: - Window setup

    private func createAndShowPanel(
        state: DetachedPeekWindowState,
        item: ClipItem,
        text: String,
        isTextEditable: Bool,
        model: AppModel
    ) {
        let view = DetachedPeekView(
            initialItem: item,
            initialText: text,
            initialIsTextEditable: isTextEditable,
            coordinator: coordinator,
            onClose: { [weak self] in self?.close(clipID: item.id) },
            onTogglePinnedOnTop: { [weak self] in
                self?.togglePinnedOnTop(for: item.id)
            },
            displayDefaults: model.defaults
        )
        .environment(model)
        .ganchoTinted()

        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = []
        let styleMask: NSWindow.StyleMask =
            Self.isUITestLaunch
            ? [.titled, .closable, .resizable, .fullSizeContentView]
            : [.titled, .nonactivatingPanel, .closable, .resizable, .fullSizeContentView]

        let panel = DetachedPeekPanel(
            clipID: item.id,
            contentRect: NSRect(origin: .zero, size: Self.defaultContentSize),
            styleMask: styleMask,
            backing: .buffered,
            defer: false)
        panels[item.id] = panel
        panel.contentViewController = hosting
        panel.title = AppLanguage.localizedString("Clip Peek")
        panel.setAccessibilityIdentifier("detached-peek-window")
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.setContentSize(Self.defaultContentSize)
        panel.contentMinSize = Self.minimumContentSize
        applyWindowLevel(to: panel, pinnedOnTop: state.isPinnedOnTop)
        place(panel, sequence: state.sequence)
        panel.delegate = self

        orderPanelFront(panel)
    }

    private func applyWindowLevel(to panel: DetachedPeekPanel, pinnedOnTop: Bool) {
        panel.isFloatingPanel = pinnedOnTop
        panel.level = pinnedOnTop ? .floating : .normal
    }

    private func place(_ panel: DetachedPeekPanel, sequence: UInt64) {
        #if DEBUG
            if CommandLine.arguments.contains("-place-panel-for-ui-test") {
                let offset = CGFloat(sequence % 4) * 26
                panel.setFrameOrigin(NSPoint(x: 540 + offset, y: 140 - offset))
                return
            }
        #endif
        guard let screen = NSScreen.underPointer ?? NSScreen.main ?? NSScreen.screens.first else {
            panel.center()
            return
        }
        let origin = DetachedPeekPlacement.frameOrigin(
            windowSize: panel.frame.size,
            visibleFrame: screen.visibleFrame,
            cascadeIndex: sequence)
        panel.setFrameOrigin(origin)
    }

    private func orderPanelFront(_ panel: DetachedPeekPanel) {
        // An inactive agent's normal-level window would open behind the active app.
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
    }

    private static var isUITestLaunch: Bool {
        #if DEBUG
            CommandLine.arguments.contains("-open-panel-on-launch")
                || CommandLine.arguments.contains("-regular-activation-for-ui-tests")
        #else
            false
        #endif
    }
}

/// Nonactivating floating peek window that stays visible across app switches
/// and handles Esc / ⌘W dismissal cleanly without affecting the quick panel.
final class DetachedPeekPanel: NSPanel {
    let clipID: UUID

    init(
        clipID: UUID,
        contentRect: NSRect,
        styleMask: NSWindow.StyleMask,
        backing: NSWindow.BackingStoreType,
        defer flag: Bool
    ) {
        self.clipID = clipID
        super.init(
            contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)
    }

    var allowsEscapeClose = true

    override var canBecomeKey: Bool { true }

    override func performClose(_ sender: Any?) {
        close()
    }

    var canCloseFromKeyboard: Bool { attachedSheet == nil && allowsEscapeClose }

    override func cancelOperation(_ sender: Any?) {
        guard canCloseFromKeyboard else { return }
        close()
    }
}
