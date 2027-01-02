import AppKit
import GanchoAppCore
import GanchoDesign
import GanchoKit
import KeyboardShortcuts
import OSLog
import SwiftUI

/// Where the panel appears. PasteNow pattern: user-configurable.
enum PanelPosition: String, CaseIterable {
    case centered
    case atCursor
    case lastPosition
}

/// Owns the floating NSPanel: nonactivating (the frontmost app keeps focus
/// focus-wise until the user acts), floating level, joins the ACTIVE space.
/// The panel instance is created once and reused — reopening is an
/// orderFront, which is what keeps open latency far under the 100ms budget.
@MainActor
final class PanelController: NSObject, NSWindowDelegate {
    private enum PreferenceKey {
        static let position = "panel-position"
        static let contentWidth = "panel-content-width"
        static let contentHeight = "panel-content-height"
    }

    private static let minimumContentSize = CGSize(width: 720, height: 460)
    private static let maximumContentSize = CGSize(width: 1_400, height: 900)

    private var panel: KeyPanel?
    var overlayIsShown = false
    var clicksBeganOnOverlay: Bool { panel?.clicksBeganOnOverlay == true }
    private var largePreviewWindow: NSWindow?
    private weak var model: AppModel?
    private var activeFileDragSource: MultiFileDragSource?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init()
    }

    /// The open interval, from `show()` to the panel's first `onAppear`. Held
    /// across the two callbacks so Instruments (and the `-measure-panel`
    /// baseline) see the true request→first-frame latency, not just the
    /// synchronous ordering cost.
    private var firstFrameInterval: OSSignpostIntervalState?
    private var firstFrameClock: ContinuousClock.Instant?
    private static let measuresFirstFrame =
        CommandLine.arguments.contains("-measure-panel")

    /// True while a drag that started inside the panel is still in flight —
    /// dropping into another app can steal key focus, and hiding the source
    /// window mid-drag would cancel the drag.
    private var isDraggingOut = false
    /// Distinguishes overlapping drag sessions so a stale watcher never
    /// clears the flag of a newer drag.
    private var dragOutGeneration = 0

    /// A hidden panel leaves its window while the store changes, then rejoins
    /// it once changes stop, catching up in one update and opening at full speed.
    private static let quietBeforeRejoin: Duration = .seconds(60)
    private var storeChangeWatch: Task<Void, Never>?
    private var rejoin: Task<Void, Never>?
    var freshOpen = PanelFreshOpen()
    /// Counts each time the panel goes from hidden to shown.
    private(set) var presentationCount = 0

    func noteCompletedAction(dismissesPanel: Bool) {
        freshOpen.noteCompletedAction(panelVisible: isVisible, dismissesPanel: dismissesPanel)
    }

    var isVisible: Bool {
        panel?.isVisible == true
    }

    func isPanelWindow(_ window: NSWindow) -> Bool { window === panel }

    /// Asks the visible panel for its shortcuts card; the key window is
    /// unreliable here, since the panel never activates the app.
    func requestShortcutsCard() {
        guard let panel else { return }
        NotificationCenter.default.post(name: .ganchoToggleShortcuts, object: panel)
    }

    var position: PanelPosition {
        get {
            PanelPosition(
                rawValue: defaults.string(forKey: PreferenceKey.position) ?? "")
                ?? .centered
        }
        set { defaults.set(newValue.rawValue, forKey: PreferenceKey.position) }
    }

    var textSize: PanelTextSize {
        get { PanelTextSize.resolved(defaults.string(forKey: PanelTextSize.storageKey)) }
        set {
            defaults.set(newValue.rawValue, forKey: PanelTextSize.storageKey)
            #if DEBUG
                // UI automation observes the semantic preference without
                // flattening the SwiftUI hierarchy into a test-only wrapper.
                panel?.setAccessibilityValue(newValue.rawValue)
            #endif
        }
    }

    /// Clip content font family for the history list and peek preview.
    var contentFont: PanelContentFont {
        get { PanelContentFont.resolved(defaults.string(forKey: PanelContentFont.storageKey)) }
        set { defaults.set(newValue.rawValue, forKey: PanelContentFont.storageKey) }
    }

    /// The ambient wash toggle; the view reads the same key through `@AppStorage`.
    var ambientTint: Bool {
        get { defaults.bool(forKey: PanelAmbientTint.storageKey) }
        set { defaults.set(newValue, forKey: PanelAmbientTint.storageKey) }
    }

    /// Off by default: a solid panel. Reads as off where glass does not exist,
    /// whatever an older version stored. The view reads the same key through `@AppStorage`.
    var translucentBackground: Bool {
        get { PanelTranslucency.isEffective(in: defaults) }
        set {
            defaults.set(newValue, forKey: PanelTranslucency.storageKey)
            if let panel { applyBackground(to: panel) }
        }
    }

    /// Standard two-line cards by default, or single-line rows in compact mode.
    var listDensity: PanelListDensity {
        get { PanelListDensity.resolved(defaults.string(forKey: PanelListDensity.storageKey)) }
        set { defaults.set(newValue.rawValue, forKey: PanelListDensity.storageKey) }
    }

    /// Whether the recent browse list orders by last paste, so a pasted clip
    /// floats to the top. Off by default; the view reads the same key through `@AppStorage`.
    var movePastedToTop: Bool {
        get { PanelPasteBehavior.isEnabled(in: defaults) }
        set { defaults.set(newValue, forKey: PanelPasteBehavior.storageKey) }
    }

    var preferredContentSize: CGSize {
        let width = defaults.double(forKey: PreferenceKey.contentWidth)
        let height = defaults.double(forKey: PreferenceKey.contentHeight)
        guard width > 0, height > 0 else { return PanelSizePreset.standard.contentSize }
        return Self.clampedContentSize(CGSize(width: width, height: height))
    }

    /// Registers the global shortcut. Called once from AppModel.init.
    func attach(model: AppModel) {
        self.model = model
        // Key down, not key up: the panel answers the press instead of waiting
        // for the user to release the shortcut.
        KeyboardShortcuts.onKeyDown(for: .togglePanel) { [weak self, weak model] in
            guard let self, let model else { return }
            self.toggle(model: model)
        }
        // Build the hosting view while idle so the first open only orders it in.
        DispatchQueue.main.async { [weak self, weak model] in
            guard let self, let model, !Self.isUITestLaunch else { return }
            _ = self.ensurePanel(model: model)
        }
        let changes = model.storeChanges.subscribe()
        storeChangeWatch = Task { [weak self] in
            for await _ in changes { self?.storeDidChange() }
        }
    }

    func toggle(model: AppModel) {
        if panel?.isVisible == true {
            hide()
        } else {
            show(model: model)
        }
    }

    func show(model: AppModel) {
        model.quickPaste.hide()
        // Panel request → first visible frame: begin here, end at the panel's
        // first onAppear (`notePanelDidAppear`). A reopen that skips the
        // onAppear (already visible) closes the interval synchronously below.
        if firstFrameInterval == nil {
            firstFrameInterval = Signpost.panelToFirstFrame.begin()
            firstFrameClock = ContinuousClock.now
        }
        let wasVisible = panel?.isVisible == true
        if !wasVisible { presentationCount &+= 1 }
        let panel = ensurePanel(model: model)
        place(panel)
        panel.makeKeyAndOrderFront(nil)
        if Self.isUITestLaunch {
            panel.orderFrontRegardless()
        }
        Task { await model.refreshRecents() }
        // Opening the panel is "I want to see my clips" — pull the latest from
        // iCloud (and push pending) so another device's recent clips appear.
        // Non-blocking: the local list shows instantly; synced clips land on
        // settle. The engine is push-driven on its own; this is the latency
        // belt-and-braces for the moment the user is actually looking.
        model.syncNow()
        // An already-visible panel re-order fires no onAppear; close the
        // interval now so it never dangles as an eternal open.
        if wasVisible {
            notePanelDidAppear()
        } else {
            NotificationCenter.default.post(name: .ganchoPanelDidShow, object: panel)
        }
    }

    /// Orders a panel that is already showing front and key again, without
    /// placing or refreshing it.
    func bringShownPanelToFront() {
        guard let panel, panel.isVisible else { return }
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
    }

    /// Called from `PanelView.onAppear` when the panel's content first renders.
    /// Ends the request→first-frame interval and, under `-measure-panel`,
    /// prints the wall-clock latency so a warm run collects an SLO baseline.
    func notePanelDidAppear() {
        guard let interval = firstFrameInterval else { return }
        Signpost.panelToFirstFrame.end(interval)
        firstFrameInterval = nil
        if Self.measuresFirstFrame, let start = firstFrameClock {
            print("panel-first-frame: \(ContinuousClock.now - start)")
        }
        firstFrameClock = nil
    }

    private func storeDidChange() {
        guard let panel, !panel.isVisible else { return }
        panel.parkContent()
        rejoin?.cancel()
        rejoin = Task { [weak self] in
            try? await Task.sleep(for: Self.quietBeforeRejoin)
            guard !Task.isCancelled, let panel = self?.panel, !panel.isVisible else { return }
            panel.restoreContent()
        }
    }

    func hide() {
        closeLargePreview()
        panel?.orderOut(nil)
    }

    /// Applies a convenient starting size without disabling ordinary AppKit
    /// edge resizing. The resulting live/manual size is persisted separately
    /// from the screen-specific frame so it also survives display changes.
    func resize(to preset: PanelSizePreset) {
        resizeContent(to: preset.contentSize)
    }

    func resizeContent(to requestedSize: CGSize) {
        let size = Self.clampedContentSize(requestedSize)
        persistContentSize(size)
        guard let model else { return }
        let panel = ensurePanel(model: model)
        var target = panel.frameRect(
            forContentRect: NSRect(
                origin: .zero, size: NSSize(width: size.width, height: size.height)))
        let current = panel.frame
        target.origin = NSPoint(
            x: current.midX - target.width / 2,
            y: current.midY - target.height / 2)
        if let screen = panel.screen ?? Self.targetScreen {
            target = panel.constrainFrameRect(target, to: screen)
        }
        panel.setFrame(target, display: true, animate: panel.isVisible)
    }

    /// Presents the selected clip as an attached, resizable sheet. Attaching it
    /// keeps the nonactivating source panel alive behind the preview and returns
    /// keyboard focus to the same search/list state when the sheet closes.
    func showLargePreview(_ item: ClipItem, model: AppModel) {
        let panel = ensurePanel(model: model)
        guard panel.attachedSheet == nil else { return }

        let hosting = NSHostingController(
            rootView: ClipLargePreview(item: item) { [weak self] in
                self?.closeLargePreview()
            }
            .environment(model)
            .ganchoTinted())
        let preview = NSWindow(contentViewController: hosting)
        preview.title = AppLanguage.localizedString("Preview")
        preview.styleMask = [.titled, .resizable, .fullSizeContentView]
        preview.titleVisibility = .hidden
        preview.titlebarAppearsTransparent = true
        preview.isReleasedWhenClosed = false
        preview.setAccessibilityIdentifier("large-preview-window")
        preview.setContentSize(NSSize(width: 900, height: 660))
        preview.contentMinSize = NSSize(width: 640, height: 420)
        preview.standardWindowButton(.closeButton)?.isHidden = true
        preview.standardWindowButton(.miniaturizeButton)?.isHidden = true
        preview.standardWindowButton(.zoomButton)?.isHidden = true
        largePreviewWindow = preview
        panel.beginSheet(preview) { [weak self] _ in
            self?.largePreviewWindow = nil
        }
    }

    func closeLargePreview() {
        guard let preview = largePreviewWindow else { return }
        if let parent = preview.sheetParent {
            parent.endSheet(preview)
        } else {
            preview.orderOut(nil)
            largePreviewWindow = nil
        }
    }

    /// Called at drag start (SwiftUI's `.onDrag` gives the source no end
    /// callback), so the session's end is observed the only way available:
    /// the mouse button releasing.
    func noteDragOutStarted() {
        dragOutGeneration += 1
        let generation = dragOutGeneration
        isDraggingOut = true
        Task { @MainActor [weak self] in
            while NSEvent.pressedMouseButtons != 0 {
                try? await Task.sleep(for: .milliseconds(80))
            }
            guard let self, self.dragOutGeneration == generation else { return }
            self.isDraggingOut = false
        }
    }

    /// Starts the AppKit-only edge of drag-out from the row's narrow responder
    /// bridge, with one NSDraggingItem per concrete file URL.
    @discardableResult
    func beginMultiFileDrag(
        _ payload: LoadedFileDragPayload, event: NSEvent,
        sourceView: NSView, model: AppModel
    ) -> Bool {
        guard event.type == .leftMouseDragged, event.window === sourceView.window,
            NSEvent.pressedMouseButtons & 1 == 1, activeFileDragSource == nil,
            payload.urls.count > 1
        else { return false }

        let source = MultiFileDragSource { [weak self, weak model] delivered in
            guard let self else { return }
            noteDragOutEnded()
            activeFileDragSource = nil
            guard delivered, let model else { return }
            Task { @MainActor in await model.noteDragOutDelivered(payload.items) }
        }
        activeFileDragSource = source
        let draggingItems = payload.urls.map { url in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            let icon =
                (NSWorkspace.shared.icon(forFile: url.path).copy() as? NSImage)
                ?? NSImage(systemSymbolName: "doc", accessibilityDescription: nil)
            icon?.size = NSSize(width: 40, height: 40)
            item.setDraggingFrame(
                NSRect(
                    x: event.locationInWindow.x - 20,
                    y: event.locationInWindow.y - 20,
                    width: 40,
                    height: 40),
                contents: icon)
            return item
        }
        let session = sourceView.beginDraggingSession(
            with: draggingItems, event: event, source: source)
        session.draggingFormation = .stack
        session.animatesToStartingPositionsOnCancelOrFail = true
        #if DEBUG
            if CommandLine.arguments.contains("-show-multi-file-drop-target") {
                let fileItemCount =
                    session.draggingPasteboard.pasteboardItems?.count(where: {
                        $0.availableType(from: [.fileURL]) != nil
                    }) ?? 0
                NotificationCenter.default.post(
                    name: .uiTestMultiFileDragStarted, object: fileItemCount)
            }
        #endif
        noteDragOutStarted()
        return true
    }

    private func noteDragOutEnded() {
        dragOutGeneration += 1
        isDraggingOut = false
    }

    /// Auto-hide when the panel loses key focus — a click in another app or
    /// window dismisses it (Spotlight-style). Held open while a preview sheet is
    /// attached, while a drag-out is in flight, and under UI tests
    /// (which drive visibility via the launch hook, not focus).
    func windowDidResignKey(_ notification: Notification) {
        guard !Self.isUITestLaunch, !isDraggingOut,
            let panel, panel.attachedSheet == nil
        else { return }
        panel.orderOut(nil)
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        persistContentSize(window.contentRect(forFrameRect: window.frame).size)
    }

    private func ensurePanel(model: AppModel) -> KeyPanel {
        if let panel { return panel }
        let hosting = NSHostingView(
            rootView: PanelView(model: model, displayDefaults: defaults)
                .environment(model)
                .ganchoTinted()
                // An unbounded maximum: on layout the hosting view clamps the window
                // to the content's limits, and the content's ideal height is smaller.
                .frame(maxWidth: .infinity, maxHeight: .infinity))
        // AppKit owns the panel frame and resize limits. Avoid remeasuring the
        // entire SwiftUI tree for unused intrinsic/minimum/maximum constraints.
        hosting.sizingOptions = []
        let styleMask: NSWindow.StyleMask =
            Self.isUITestLaunch
            ? [.titled, .closable, .resizable, .fullSizeContentView]
            : [.titled, .nonactivatingPanel, .resizable, .fullSizeContentView]
        let preferredSize = preferredContentSize
        let created = KeyPanel(
            contentRect: NSRect(origin: .zero, size: preferredSize),
            // Chromeless floating panel (Spotlight-style): titled so AppKit
            // reliably creates and orders it, with the title bar made
            // transparent and controls hidden below. Dismissed with Escape.
            styleMask: styleMask,
            backing: .buffered, defer: false)
        created.overlayIsShown = { [weak self] in self?.overlayIsShown == true }
        created.title = "Gancho"
        created.setAccessibilityIdentifier("history-panel")
        #if DEBUG
            created.setAccessibilityValue(textSize.rawValue)
        #endif
        created.titleVisibility = .hidden
        created.titlebarAppearsTransparent = true
        // Moved from its top strip (`WindowDragArea`), never from a row: a row
        // drag carries a clip, not the panel.
        created.isMovableByWindowBackground = false
        // Nonactivating panels must survive app deactivation: the user's
        // editor/browser remains the focused app while Gancho floats above it.
        created.hidesOnDeactivate = false
        created.standardWindowButton(.closeButton)?.isHidden = true
        created.standardWindowButton(.miniaturizeButton)?.isHidden = true
        created.standardWindowButton(.zoomButton)?.isHidden = true
        created.level = .floating
        // Active-space behavior: the panel follows the user, never drags
        // them to another space.
        created.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        applyBackground(to: created)
        created.contentView = hosting
        created.contentMinSize = NSSize(
            width: Self.minimumContentSize.width, height: Self.minimumContentSize.height)
        created.contentMaxSize = NSSize(
            width: Self.maximumContentSize.width, height: Self.maximumContentSize.height)
        // UI tests use a disposable defaults suite; do not let them read or
        // mutate the developer's screen-specific NSWindow autosave domain.
        #if DEBUG
            if AppModel.uiTestDefaultsSuiteName() == nil {
                created.setFrameAutosaveName("gancho-panel")
            }
        #else
            created.setFrameAutosaveName("gancho-panel")
        #endif
        created.isReleasedWhenClosed = false
        created.delegate = self
        panel = created
        return created
    }

    private func applyBackground(to panel: NSPanel) {
        var translucent = translucentBackground
        #if DEBUG
            if CommandLine.arguments.contains("-opaque-panel-for-ui-test") { translucent = false }
        #endif
        panel.isOpaque = !translucent
        panel.backgroundColor =
            translucent ? .clear : NSColor(GanchoTokens.Palette.surface(.panel))
        // Glass carries its own depth (a shadow reads as a dark hairline around
        // it); a solid panel needs the shadow to separate from the windows below.
        panel.hasShadow = !translucent
    }

    private func persistContentSize(_ requestedSize: CGSize) {
        let size = Self.clampedContentSize(requestedSize)
        defaults.set(size.width, forKey: PreferenceKey.contentWidth)
        defaults.set(size.height, forKey: PreferenceKey.contentHeight)
    }

    private static func clampedContentSize(_ requestedSize: CGSize) -> CGSize {
        CGSize(
            width: min(
                max(requestedSize.width, minimumContentSize.width), maximumContentSize.width),
            height: min(
                max(requestedSize.height, minimumContentSize.height), maximumContentSize.height))
    }

    private static var isUITestLaunch: Bool {
        CommandLine.arguments.contains("-open-panel-on-launch")
    }

    private func place(_ panel: NSPanel) {
        if CommandLine.arguments.contains("-place-panel-for-ui-test") {
            // Fixed global coordinates keep synthesized drags away
            // from a stale autosaved frame on another or disconnected screen.
            panel.setFrameOrigin(NSPoint(x: 100, y: 100))
            return
        }
        switch position {
        case .lastPosition:
            // Frame autosave already restored it. If the saved display is no
            // longer reachable, fall back to the current pointer screen.
            guard !panel.frame.intersectsAnyScreen else {
                break
            }
            center(panel)
        case .centered:
            center(panel)
        case .atCursor:
            let mouse = NSEvent.mouseLocation
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
                ?? Self.targetScreen
            {
                let origin = PanelPlacement.clampedAtCursorOrigin(
                    cursor: mouse, panelSize: panel.frame.size, visibleFrame: screen.visibleFrame)
                panel.setFrameOrigin(origin)
            } else {
                panel.setFrameOrigin(
                    NSPoint(x: mouse.x - panel.frame.width / 2, y: mouse.y - panel.frame.height))
            }
        }
    }

    private func center(_ panel: NSPanel) {
        guard let screen = Self.targetScreen else { return }
        let frame = screen.visibleFrame
        panel.setFrameOrigin(
            NSPoint(
                x: frame.midX - panel.frame.width / 2,
                y: frame.midY - panel.frame.height / 2))
    }

    private static var targetScreen: NSScreen? { NSScreen.underPointer }
}

extension PanelController {
    /// The menu entries' way in, which opens the panel first.
    func showShortcuts(model: AppModel) {
        if !isVisible { show(model: model) }
        // A panel on its first open only hears notifications from the next turn.
        DispatchQueue.main.async {
            guard self.panel?.attachedSheet == nil else { return }
            self.requestShortcutsCard()
        }
    }
}

/// Retained only for the lifetime of one AppKit drag. The source owns no app
/// state; it reports the negotiated result back to `PanelController` and is
/// released immediately when the session ends.
@MainActor
private final class MultiFileDragSource: NSObject, NSDraggingSource {
    private let onEnd: (Bool) -> Void

    init(onEnd: @escaping (Bool) -> Void) {
        self.onEnd = onEnd
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }

    func draggingSession(
        _ session: NSDraggingSession, endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        onEnd(!operation.isEmpty)
    }
}

extension NSRect {
    fileprivate var intersectsAnyScreen: Bool {
        NSScreen.screens.contains { intersects($0.visibleFrame) }
    }
}

/// Borderless-ish nonactivating panels refuse key status by default; the
/// search field needs it for type-to-search.
final class KeyPanel: NSPanel {
    static let toggleRequestKey = "request"
    static let zoomRequestKey = "zoomRequest"

    override var canBecomeKey: Bool { true }

    var overlayIsShown: () -> Bool = { false }
    /// The click that dismisses an overlay is the first of a pair, and the second
    /// reaches the row below as a double-click.
    private(set) var clicksBeganOnOverlay = false

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, event.clickCount == 1 {
            clicksBeganOnOverlay = overlayIsShown()
        }
        super.sendEvent(event)
    }

    /// SwiftUI keeps re-rendering a hosting view in an ordered-out window; parked
    /// content is out of the window and always returns before the panel shows.
    private var parkedContent: NSView?

    override func orderOut(_ sender: Any?) {
        let wasVisible = isVisible
        super.orderOut(sender)
        if wasVisible {
            NotificationCenter.default.post(name: .ganchoPanelDidHide, object: self)
        }
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        restoreContent()
        super.makeKeyAndOrderFront(sender)
    }

    override func orderFront(_ sender: Any?) {
        restoreContent()
        super.orderFront(sender)
    }

    override func orderFrontRegardless() {
        restoreContent()
        super.orderFrontRegardless()
    }

    func parkContent() {
        guard !isVisible, parkedContent == nil, let content = contentView else { return }
        parkedContent = content
        contentView = NSView(frame: content.frame)
    }

    func restoreContent() {
        guard let content = parkedContent else { return }
        parkedContent = nil
        contentView = content
    }

    /// The panel is created once and reused (reopening is an `orderFront`), so
    /// any close request (⌘W, a programmatic close) hides it rather than
    /// destroying the instance.
    override func performClose(_ sender: Any?) {
        orderOut(sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags == .command, event.charactersIgnoringModifiers == "/" {
            // A held key must not flicker the card; a declined toggle (inline edit,
            // sheet) falls through like any unhandled key.
            if event.isARepeat { return true }
            let request = ShortcutsToggleRequest()
            NotificationCenter.default.post(
                name: .ganchoToggleShortcuts, object: self,
                userInfo: [Self.toggleRequestKey: request])
            if request.handled { return true }
        }
        if let zoom = PanelZoomCommand.matching(
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            command: flags.contains(.command),
            option: flags.contains(.option),
            control: flags.contains(.control)
        ) {
            let request = PanelZoomRequest(command: zoom, isRepeat: event.isARepeat)
            NotificationCenter.default.post(
                name: .ganchoZoomTextSize, object: self,
                userInfo: [Self.zoomRequestKey: request])
            if request.handled { return true }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Carried by the ⌘/ notification: the panel sets `handled` only when it toggled.
final class ShortcutsToggleRequest {
    var handled = false
}

extension Notification.Name {
    static let ganchoPanelDidHide = Notification.Name("com.johnny4young.gancho.panel-did-hide")
    /// The panel went from hidden to shown (never a re-order of a visible one).
    static let ganchoPanelDidShow = Notification.Name("com.johnny4young.gancho.panel-did-show")
    static let ganchoToggleShortcuts = Notification.Name(
        "com.johnny4young.gancho.panel-toggle-shortcuts")
    static let ganchoZoomTextSize = Notification.Name(
        "com.johnny4young.gancho.panel-zoom-text-size")
}
