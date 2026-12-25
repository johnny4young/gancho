import AppKit
import GanchoAppCore
import GanchoDesign
import GanchoKit
import KeyboardShortcuts
import SwiftUI

/// Observable state for the cursor-anchored Quick Paste mini-list.
@Observable
@MainActor
final class QuickPasteSession {
    var items: [ClipItem] = []
    var selectedIndex = 0
    var orderByLastUsed = false
    private var pasteInFlight: UUID?
    private var revision = 0

    var selectedItem: ClipItem? {
        items.indices.contains(selectedIndex) ? items[selectedIndex] : nil
    }

    func replaceItems(_ newItems: [ClipItem], orderByLastUsed: Bool) {
        items = newItems
        // A paste into iPhone Mirroring may still be waiting for its check.
        pasteInFlight = nil
        self.orderByLastUsed = orderByLastUsed
        selectedIndex = 0
        revision &+= 1
    }

    /// Re-checks the rows against the store: vanished clips go, changed ones
    /// update in place, new ones never appear. The selection stays on the same
    /// clip when it survives. A result that lost a race with a newer refresh or
    /// open is dropped.
    func refresh(using model: AppModel) async {
        revision &+= 1
        let started = revision
        var latest: [ClipItem] = []
        for item in items {
            do {
                if let current = try await model.visibleItem(id: item.id) { latest.append(current) }
            } catch {
                // An unreadable row stays: only a confirmed absence removes it.
                latest.append(item)
            }
        }
        guard revision == started else { return }
        let selectedID = selectedItem?.id
        let fresh = QuickPasteSelection.reconciledRows(current: items, latest: latest)
            .filter { !model.pendingDeletionIDs.contains($0.id) }
        items = fresh
        selectedIndex = QuickPasteSelection.reconciledIndex(
            selectedID: selectedID, previousIndex: selectedIndex, in: fresh)
    }

    /// Keys, Return and clicks share one paste at a time: the panel only hides
    /// once the clip's content has loaded.
    func paste(_ item: ClipItem, asPlainText: Bool, using model: AppModel) {
        guard pasteInFlight == nil else { return }
        let request = UUID()
        pasteInFlight = request
        let delivery = model.pasteDelivering(item, asPlainText: asPlainText)
        Task { [weak self] in
            let result = await delivery.value
            if self?.pasteInFlight == request { self?.pasteInFlight = nil }
            // The clip could not be read, so the list is stale: show what is left.
            if result == .unavailable { await self?.refresh(using: model) }
        }
    }

    func moveSelection(by delta: Int) {
        selectedIndex = QuickPasteSelection.movedIndex(
            selectedIndex, by: delta, count: items.count)
    }

    func item(forNumber number: Int) -> ClipItem? {
        let index = number - 1
        return items.indices.contains(index) ? items[index] : nil
    }

    func reconcilePendingDeletions(_ pendingIDs: Set<UUID>) {
        guard !pendingIDs.isEmpty else { return }
        items.removeAll { pendingIDs.contains($0.id) }
        selectedIndex = QuickPasteSelection.clampedIndex(selectedIndex, count: items.count)
    }
}

/// Owns the compact, cursor-anchored floating Quick Paste panel. Separate from
/// `PanelController` so its lifecycle and notifications stay isolated from the
/// main history panel.
@MainActor
final class QuickPasteController: NSObject, NSWindowDelegate {
    private var panel: QuickPastePanel?
    private var hostingController: NSHostingController<AnyView>?
    private var contentSize: CGSize = .zero
    private weak var model: AppModel?
    private let defaults: UserDefaults
    private let session = QuickPasteSession()
    private var showGeneration = 0
    private var isShowPending = false
    private var anchorCursor: CGPoint = .zero
    private var defaultsObserver: NSObjectProtocol?
    private var storeChangeWatch: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init()
        // `queue: .main` would make a background defaults write wait for main. AppKit writes
        // defaults while it loads fonts, so that wait can deadlock the launch.
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, let panel = self.panel else { return }
                self.applyBackground(to: panel)
            }
        }
    }

    var isVisible: Bool {
        panel?.isVisible == true
    }

    func attach(model: AppModel) {
        self.model = model
        storeChangeWatch?.cancel()
        let changes = model.storeChanges.subscribe()
        storeChangeWatch = Task { [weak self, weak model] in
            for await _ in StoreChangeCoalescer().batches(of: changes) {
                guard let self, let model, self.isVisible else { continue }
                await self.session.refresh(using: model)
            }
        }
        KeyboardShortcuts.onKeyDown(for: .quickPaste) { [weak self, weak model] in
            guard let self, let model else { return }
            self.toggle(model: model)
        }
    }

    func toggle(model: AppModel) {
        if isVisible || isShowPending {
            hide()
        } else {
            show(model: model)
        }
    }

    func show(model: AppModel) {
        if model.panel.isVisible {
            model.panel.hide()
        }
        model.refreshPasteTarget()
        showGeneration &+= 1
        let generation = showGeneration
        let cursor = NSEvent.mouseLocation
        let heldModifiers = NSEvent.modifierFlags
        isShowPending = true
        Task { @MainActor [weak self, weak model] in
            guard let self, let model else { return }
            let items = await model.quickPasteItems()
            guard self.showGeneration == generation else { return }
            self.isShowPending = false
            guard let items else { return }
            self.present(items: items, cursor: cursor, heldModifiers: heldModifiers, model: model)
        }
    }

    func hide() {
        showGeneration &+= 1
        isShowPending = false
        panel?.orderOut(nil)
    }

    func bringShownPanelToFront() {
        guard let panel, panel.isVisible else { return }
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard Self.panelConfiguration.hidesOnResignKey else { return }
        hide()
    }

    private func present(
        items: [ClipItem], cursor: CGPoint, heldModifiers: NSEvent.ModifierFlags, model: AppModel
    ) {
        session.replaceItems(items, orderByLastUsed: model.panel.movePastedToTop)
        let panel = ensurePanel(model: model)
        panel.title = AppLanguage.localizedString("Quick Paste")
        panel.holdHotkeyModifiers(heldModifiers)
        anchorCursor = cursor
        applyBackground(to: panel)
        // Measure intrinsic SwiftUI height directly via `NSHostingController.sizeThatFits`
        // so `.titled` titlebar metrics never inflate the compact list height.
        if let hostingController {
            let typeScale = PanelTextSize.resolved(
                defaults.string(forKey: PanelTextSize.storageKey)
            ).scale
            let fitted = hostingController.sizeThatFits(
                in: CGSize(width: 320 * typeScale, height: 10_000))
            if fitted.width > 0, fitted.height > 0 {
                panel.setFrame(NSRect(origin: panel.frame.origin, size: fitted), display: false)
            }
        }
        place(panel, cursor: cursor)
        panel.makeKeyAndOrderFront(nil)
        if Self.isUITestLaunch {
            panel.orderFrontRegardless()
        }
    }

    private func updateMeasuredContentSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        contentSize = size
        guard let panel, panel.isVisible else { return }
        let current = panel.frame
        guard abs(current.width - size.width) > 0.5 || abs(current.height - size.height) > 0.5
        else { return }
        // Re-place at the invoking cursor so a taller list stays on screen.
        panel.setFrame(NSRect(origin: current.origin, size: size), display: true)
        place(panel, cursor: anchorCursor)
    }

    private func ensurePanel(model: AppModel) -> QuickPastePanel {
        if let panel { return panel }
        let root = AnyView(
            QuickPasteView(
                session: session,
                displayDefaults: defaults,
                onContentSizeChange: { [weak self] size in
                    self?.updateMeasuredContentSize(size)
                }
            )
            .environment(model)
            .ganchoTinted())
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = []
        // Chromeless full-size-content panel: strip the transparent titlebar safe-area
        // inset so the surface fills edge-to-edge with no top or bottom gap.
        hosting.safeAreaRegions = []
        let configuration = Self.panelConfiguration
        let created = QuickPastePanel(
            contentRect: NSRect(origin: .zero, size: NSSize(width: 320, height: 64)),
            styleMask: configuration.styleMask,
            backing: .buffered,
            defer: false)
        created.title = AppLanguage.localizedString("Quick Paste")
        created.setAccessibilityIdentifier("quick-paste-panel")
        created.titleVisibility = .hidden
        created.titlebarAppearsTransparent = true
        created.isMovableByWindowBackground = false
        created.hidesOnDeactivate = configuration.hidesOnDeactivate
        created.standardWindowButton(.closeButton)?.isHidden = true
        created.standardWindowButton(.miniaturizeButton)?.isHidden = true
        created.standardWindowButton(.zoomButton)?.isHidden = true
        created.level = configuration.level
        created.collectionBehavior = configuration.collectionBehavior
        applyBackground(to: created)
        created.contentViewController = hosting
        created.isReleasedWhenClosed = false
        created.delegate = self
        created.onKeyCommand = { [weak self] command in
            self?.handle(command)
        }
        hostingController = hosting
        panel = created
        return created
    }

    private func handle(_ command: QuickPasteKeyCommand) {
        guard let model else { return }
        switch command {
        case .dismiss:
            hide()
        case .moveSelection(let delta):
            session.moveSelection(by: delta)
        case .pasteSelected(let asPlainText):
            guard let item = session.selectedItem else {
                hide()
                return
            }
            session.paste(item, asPlainText: asPlainText, using: model)
        case .pasteNumber(let number, let asPlainText):
            guard let item = session.item(forNumber: number) else { return }
            session.paste(item, asPlainText: asPlainText, using: model)
        }
    }

    private func applyBackground(to panel: NSPanel) {
        var translucent = PanelTranslucency.isEffective(in: defaults)
        #if DEBUG
            if CommandLine.arguments.contains("-opaque-panel-for-ui-test") { translucent = false }
        #endif
        panel.isOpaque = !translucent
        panel.backgroundColor =
            translucent ? .clear : NSColor(GanchoTokens.Palette.surface(.panel))
        panel.hasShadow = !translucent
    }

    private func place(_ panel: NSPanel, cursor: CGPoint) {
        if CommandLine.arguments.contains("-place-panel-for-ui-test") {
            panel.setFrameOrigin(NSPoint(x: 120, y: 120))
            return
        }
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) })
            ?? NSScreen.underPointer
        {
            let origin = PanelPlacement.clampedAtCursorOrigin(
                cursor: cursor, panelSize: panel.frame.size, visibleFrame: screen.visibleFrame)
            panel.setFrameOrigin(origin)
        } else {
            panel.setFrameOrigin(
                NSPoint(x: cursor.x - panel.frame.width / 2, y: cursor.y - panel.frame.height))
        }
    }

    private static var isUITestLaunch: Bool {
        CommandLine.arguments.contains("-open-quick-paste-on-launch")
    }

    private static var panelConfiguration: QuickPastePanelConfiguration {
        .resolved(isUITestLaunch: isUITestLaunch)
    }
}

/// Dedicated nonactivating floating panel for Quick Paste. Kept separate from
/// `KeyPanel` so it never broadcasts main-panel notifications.
final class QuickPastePanel: NSPanel {
    var onKeyCommand: ((QuickPasteKeyCommand) -> Void)?
    private var heldModifiers = QuickPasteHeldModifiers()

    func holdHotkeyModifiers(_ flags: NSEvent.ModifierFlags) {
        heldModifiers = QuickPasteHeldModifiers(
            option: flags.contains(.option), command: flags.contains(.command),
            control: flags.contains(.control))
    }

    override func flagsChanged(with event: NSEvent) {
        _ = freshModifiers(event)
        super.flagsChanged(with: event)
    }

    override var canBecomeKey: Bool { true }

    override func performClose(_ sender: Any?) {
        orderOut(sender)
    }

    override func cancelOperation(_ sender: Any?) {
        onKeyCommand?(.dismiss)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleKeyEvent(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if handleKeyEvent(event) { return }
        super.keyDown(with: event)
    }

    private func freshModifiers(_ event: NSEvent) -> QuickPasteHeldModifiers.Pressed {
        let flags = event.modifierFlags
        return heldModifiers.fresh(
            option: flags.contains(.option), command: flags.contains(.command),
            control: flags.contains(.control))
    }

    private func handleKeyEvent(_ event: NSEvent) -> Bool {
        let pressed = freshModifiers(event)
        guard
            let command = QuickPasteKeyCommand.resolve(
                charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                keyCode: event.keyCode,
                option: pressed.option,
                command: pressed.command,
                control: pressed.control
            )
        else { return false }
        if event.isARepeat {
            if case .moveSelection = command {
                onKeyCommand?(command)
            }
            return true
        }
        onKeyCommand?(command)
        return true
    }
}
