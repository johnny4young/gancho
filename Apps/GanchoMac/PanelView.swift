import AppKit
import ClipboardCore
import Combine
import GanchoAI
import GanchoAppCore
import GanchoDesign
import GanchoKit
import KeyboardShortcuts
import SwiftUI

// PanelView remains the main keyboard/navigation owner while stable
// presentation slices move into focused views and tested app-layer policies.
// swiftlint:disable file_length

/// The localized pill labels for the type-filter rail. `ClipKindFilter` itself
/// (cases + `matches`/`tintKind`) lives in `GanchoAppCore` so `PanelSearchModel`
/// can narrow results without importing SwiftUI.
extension ClipKindFilter {
    var title: LocalizedStringResource {
        switch self {
        case .all: "All"
        case .links: "Links"
        case .code: "Code"
        case .colors: "Colors"
        case .images: "Images"
        case .secrets: "Secrets"
        }
    }

    /// The chip glyph: the kind's own symbol, or a grid for "All".
    var symbolName: String {
        tintKind?.symbolName ?? "square.grid.2x2"
    }
}

/// Drives the new-board / rename-board name prompt. `newForClip` is the
/// per-clip "Add to board → New board…" path: it prompts for a name, then files
/// that clip into the board it creates.
private enum BoardSheet: Identifiable {
    case new
    case newForClip(ClipItem)
    case rename(Pinboard)

    var id: String {
        switch self {
        case .new: "new"
        case .newForClip(let clip): "new-\(clip.id.uuidString)"
        case .rename(let board): board.id.uuidString
        }
    }
}

/// Which zone owns the keyboard: the search field (list navigation) or the
/// peek (its action list). → moves focus into the peek, ← returns to the list.
enum PanelFocus: Hashable { case search, peek }

// PanelView owns coordinated search, rails, peek, and sheet state; keep the
// size exception local while those remaining responsibilities are split.
// swiftlint:disable type_body_length
/// The floating history panel: compact, keyboard-first (the explicit design
/// decision vs Paste's full-width drawer). Every interaction works without
/// a mouse: type-to-search, ↑↓ to navigate, → into the peek, Enter to paste.
struct PanelView: View {
    // swiftlint:enable type_body_length
    @Environment(AppModel.self) private var model
    @FocusState private var focus: PanelFocus?
    /// The search + list state (query, results, filters, selection, paging,
    /// grouping) — lifted into `PanelSearchModel` so it is `@Observable` and
    /// unit-testable; the view keeps presentation only.
    @State private var search: PanelSearchModel
    @State private var pasteTask: Task<Void, Never>?
    @State private var pendingPaste: (request: UUID, key: PanelSearchModel.PasteRequestKey)?
    /// Selected-clip preview identity, loading, and editability. The model
    /// rejects stale/cancelled results before the peek can render them.
    @State private var preview: PanelPreviewModel
    /// Non-nil when the keyboard moved up into the filter/board rails.
    @State private var railFocus: RailFocus?
    @State private var scopeCounts = PanelScopeCounts()
    @State private var storeRevision = 0
    @State private var storeRefreshDeferred = false
    @State private var panelOpenCount = 0
    /// The `device:` token's choices, read when the panel opens.
    @State private var deviceNames: [String] = []
    /// The other modes and scopes, counted, while the query matches nothing,
    /// with the query they answer so a stale probe never shows for a new one.
    @State private var alternatives: [PanelAlternativeResult] = []
    @State private var alternativesKeyFound: PanelAlternativesKey?
    /// Re-read when defaults change, so a newly recorded shortcut shows at once.
    @State private var privateModeShortcut = KeyboardShortcuts.getShortcut(
        for: .togglePrivateMode)?.description
    @State private var boardSheet: BoardSheet?
    @State private var boardNameField = ""
    /// The board a destructive "Delete board" is awaiting confirmation on.
    @State private var boardPendingDeletion: Pinboard?
    @State private var presentedSheet: PanelSheetPresentations.Sheet?
    /// Stays true while a dismissed sheet is still animating out.
    @State private var sheetIsOnScreen = false
    /// "Ask your clipboard": the grounded answer + its source clips, and whether
    /// the on-device model is currently answering.
    @State private var answer: AppModel.ClipboardAnswer?
    @State private var isAsking = false
    @State private var askTask: Task<Void, Never>?
    /// The keyboard cheat-sheet overlay (⌘/ or the empty-state footer hint): surfaces
    /// the power shortcuts (⌘P/⌘S/⌥⏎/⌘1-9) that the footer hints can't fit.
    @State private var showShortcuts = false
    /// The paste stack takes the peek: on request, and whenever a run is on.
    @State private var showsStack = false
    /// The ⌘B board picker overlay for the selected clip.
    @State private var showBoardPicker = false
    /// Where focus returns when the board picker closes (the list or the peek).
    @State private var boardPickerReturnFocus: PanelFocus = .search
    /// The custom ⌘F filter popover overlay.
    @State private var showFilterPopover = false
    /// Where focus returns when the filter popover closes.
    @State private var filterPopoverReturnFocus: PanelFocus = .search
    /// An inline editor in the peek owns the keyboard.
    @State private var peekIsEditingInline = false
    @State private var peekActionPanelIsOpen = false
    /// Measured outside the peek's per-clip identity, so a new selection
    /// starts at the right density. Starts short, like the default preset.
    @State private var peekIsShort = true
    /// Inner viewport height of the Peek scroll area, kept outside `.id(selected.id)`
    /// so image previews never reset height when switching clips.
    @State private var peekViewportHeight: CGFloat
    nonisolated private static let shortPeekHeight: CGFloat = 500
    /// ⌘↑/⌘↓ search recall: the loaded recall list (newest first), the
    /// cursor into it, and the entry we last applied — so `onChange` can tell
    /// "user typed" (ends the session) from "we recalled" (keeps it).
    @State private var searchHistory: [String] = []
    @State private var historyCursor: Int?
    @State private var recalledQuery: String?
    /// Set only by the opt-in debug probe used by the signed drag smoke.
    @State private var uiTestPreparedFileCount = 0
    @State private var uiTestStartedFileCount = 0
    @AppStorage private var panelTextSizeRaw: String
    @AppStorage private var panelContentFontRaw: String
    /// One selection highlight shared by every row (see `ClipCard`).
    @Namespace private var selectionNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage private var ambientTintEnabled: Bool
    @AppStorage private var translucentBackground: Bool
    @AppStorage private var panelLayoutRaw: String
    @AppStorage private var panelListDensityRaw: String
    @AppStorage private var movePastedToTop: Bool
    /// When the first paste-back landed; nil until then.
    @AppStorage private var firstPasteBackAt: Double?
    /// What the gallery currently fits; 1 while the list is showing.
    @State private var galleryColumns = 2
    /// Bumped by ⌘K (and ⌘T); the peek opens its action panel on each change.
    @State private var transformRequest = 0
    @State private var revealRequest = 0
    @State private var popOutRequest = 0
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var colorScheme

    init(model: AppModel, displayDefaults: UserDefaults = .standard) {
        _search = State(
            wrappedValue: PanelSearchModel(
                source: model,
                initialResults: model.recentItems,
                ordersByLastUsed: PanelPasteBehavior.isEnabled(in: displayDefaults)))
        _preview = State(wrappedValue: PanelPreviewModel())
        _peekViewportHeight = State(
            initialValue: max(220, model.panel.preferredContentSize.height - 216))
        _panelTextSizeRaw = AppStorage(
            wrappedValue: PanelTextSize.standard.rawValue,
            PanelTextSize.storageKey,
            store: displayDefaults)
        _panelContentFontRaw = AppStorage(
            wrappedValue: PanelContentFont.geist.rawValue,
            PanelContentFont.storageKey,
            store: displayDefaults)
        _ambientTintEnabled = AppStorage(
            wrappedValue: false, PanelAmbientTint.storageKey, store: displayDefaults)
        _translucentBackground = AppStorage(
            wrappedValue: false, PanelTranslucency.storageKey, store: displayDefaults)
        _panelLayoutRaw = AppStorage(
            wrappedValue: PanelLayout.list.rawValue, PanelLayout.storageKey, store: displayDefaults)
        _panelListDensityRaw = AppStorage(
            wrappedValue: PanelListDensity.standard.rawValue,
            PanelListDensity.storageKey,
            store: displayDefaults)
        _movePastedToTop = AppStorage(
            wrappedValue: false, PanelPasteBehavior.storageKey, store: displayDefaults)
        _firstPasteBackAt = AppStorage(PanelFirstRunStage.pasteBackKey, store: displayDefaults)
    }

    /// Zero-size buttons that claim command-level shortcuts. The search
    /// field is the first responder for type-to-search, so a plain key handler
    /// never sees ⌘V — the field editor consumes it as native "paste" and dumps
    /// the clipboard into the query. A keyboardShortcut is resolved as a command
    /// (ahead of the field editor), so ⌘V pastes the SELECTED clip like Enter.
    private var commandShortcutButtons: some View {
        Group {
            Button("") { pasteSelected(plain: false) }
                .keyboardShortcut("v", modifiers: .command)
            Button("") {
                pasteSelected(plain: true)
            }
            .keyboardShortcut("v", modifiers: [.command, .option])
            Button("") {
                // The large preview shows everything, so not while previews are hidden.
                if let item = search.selectedItem, !model.previewsHidden {
                    model.panel.showLargePreview(item, model: model)
                }
            }
            .keyboardShortcut("y", modifiers: .command)
            Button("") {
                if !stackIsShown, !peekIsEditingInline, search.selectedItem != nil,
                    !model.previewsHidden
                {
                    popOutRequest += 1
                }
            }
            .keyboardShortcut("o", modifiers: .command)
            Button("") {
                if let item = search.selectedItem,
                    ClipQuickOpenTarget.canOfferOpenURL(
                        item: item, previewsHidden: model.previewsHidden)
                {
                    model.openInBrowser(item, dismissesMainPanel: true)
                }
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            Button("") {
                if let item = search.selectedItem,
                    ClipQuickOpenTarget.canOfferRevealInFinder(
                        item: item, previewsHidden: model.previewsHidden)
                {
                    model.revealInFinder(item, dismissesMainPanel: true)
                }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            // ⌘G flips list ↔ gallery. As a command it beats the field editor,
            // which would otherwise take ⌘G as "find next".
            Button("") { panelLayoutRaw = layout.toggled.rawValue }
                .keyboardShortcut("g", modifiers: .command)
            // ⌘D toggles compact single-line rows (exiting gallery into compact list).
            Button("") { toggleListDensity() }
                .keyboardShortcut("d", modifiers: .command)
            // ⌘F toggles the custom filter popover; ⇧⌘F cycles the type filter.
            Button("") { toggleFilterPopover() }
                .keyboardShortcut("f", modifiers: .command)
            Button("") {
                search.kindFilter = search.kindFilter.next
                search.selectedIndex = 0
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            // ⌘[ and ⌘] switch to the previous/next board directly.
            Button("") { cycleBoard(.previousBoard) }
                .keyboardShortcut("[", modifiers: .command)
            Button("") { cycleBoard(.nextBoard) }
                .keyboardShortcut("]", modifiers: .command)
            Button("") {
                search.searchMode = search.searchMode.next(includingMeaning: meaningAvailable)
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])
            // ⇧⌘C reads the selected image's text into the peek. Return keeps
            // pasting; the OCR action never takes position 0 of the peek list.
            Button("") {
                if let item = search.selectedItem { model.copyImageText(item, surface: .peek) }
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            // ⌘K opens the selected clip's action panel; ⌘T stays as an alias.
            Button("") { transformRequest += 1 }
                .keyboardShortcut("k", modifiers: .command)
            Button("") { transformRequest += 1 }
                .keyboardShortcut("t", modifiers: .command)
            // ⌘R shows the selected secret for its window, or hides it again.
            Button("") { revealRequest += 1 }
                .keyboardShortcut("r", modifiers: .command)
            Button("") { GanchoMenuBarCommand.settings.perform(on: model) }
                .keyboardShortcut(",", modifiers: .command)
            ToastUndoShortcut()
        }
        // A field being edited owns ⌘V and friends; these would act on the list behind it.
        .disabled(
            peekIsEditingInline || showBoardPicker || showFilterPopover || showShortcuts
                || model.isSyncOptInPromptPresented
                || presentedSheet != nil || boardSheet != nil || boardPendingDeletion != nil
        )
        .overlay {
            // Window-level Escape fallback when focus is not in the peek or a modal,
            // so Escape still works after clicking toolbar buttons or clearing the query.
            Button("") { handleEscape() }
                .keyboardShortcut(.cancelAction)
                .disabled(
                    focus == .peek || (peekIsEditingInline && !peekActionPanelIsOpen)
                        || showBoardPicker || showFilterPopover
                        || presentedSheet != nil || boardSheet != nil
                        || boardPendingDeletion != nil
                )
        }
        // Only their shortcuts matter: Tab must not stop on buttons nobody can see.
        .focusable(false)
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    private var panelFocusContent: some View {
        panelContent
            .environment(\.panelTypeScale, PanelTextSize.resolved(panelTextSizeRaw).scale)
            .environment(\.panelContentFont, PanelContentFont.resolved(panelContentFontRaw))
            // A capture must not swap the peek, an inline edit or the board picker's
            // target out from under the user once they leave the search field.
            .onChange(of: peekIsEditingInline) { _, editing in
                if editing {
                    search.endNewestFollow()
                    showFilterPopover = false
                }
            }
            .onChange(of: focus) { _, newFocus in
                guard newFocus != .search else { return }
                search.endNewestFollow()
                // The rail's ring answers only to the field's keys; ⇧Tab would strand it.
                railFocus = nil
            }
            // The list reloads and replaces the peek, so focus can't stay in it.
            .onChange(of: PanelListScope(search)) {
                filterPopoverReturnFocus = .search
                if focus == .peek { focus = .search }
            }
            .onChange(of: model.isSyncOptInPromptPresented) { _, presented in
                if presented {
                    focus = nil
                    showFilterPopover = false
                } else if model.panel.isVisible, !showBoardPicker, !showFilterPopover,
                    !peekIsEditingInline
                {
                    focus = .search
                }
            }
            .onAppear {
                // Lazily built panels (UI tests) reach their first frame here; a
                // prewarmed panel closes the interval from the show notification.
                model.panel.notePanelDidAppear()
                model.refreshPasteTarget()
                search.followNewestClip()
                if model.panel.consumePendingShortcutsOnShow() {
                    openKeyboardShortcutsIfAllowed()
                }
                // Defer one runloop: on the FIRST open the field editor isn't
                // ready when onAppear fires, so an immediate focus is dropped
                // (arrow keys beep). The notification below re-grabs it on every
                // key transition, which covers first open and reopens alike.
                DispatchQueue.main.async {
                    if !model.isSyncOptInPromptPresented { focus = .search }
                }
            }
            .onReceive(
                NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
            ) { notification in
                guard let window = notification.object as? NSWindow,
                    model.panel.isPanelWindow(window), !showBoardPicker, !showFilterPopover,
                    !peekIsEditingInline, !model.isSyncOptInPromptPresented
                else { return }
                // A completion window returning key status must not redirect the
                // remainder of an inline edit into the search field.
                focus = .search
            }
            .onReceive(
                NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)
            ) { notification in
                guard let window = notification.object as? NSWindow,
                    model.panel.isPanelWindow(window)
                else { return }
                // Return in a prompt's field takes the shared field editor back after
                // the panel is already key, so focus the search again a turn later.
                DispatchQueue.main.async {
                    guard window.isKeyWindow, !showBoardPicker, !showFilterPopover,
                        !peekIsEditingInline, !model.isSyncOptInPromptPresented
                    else { return }
                    focus = .search
                }
            }
            .onReceive(
                NSWorkspace.shared.notificationCenter.publisher(
                    for: NSWorkspace.didActivateApplicationNotification)
            ) { _ in model.refreshPasteTarget() }
    }

    private var panelVisibilityContent: some View {
        panelFocusContent
            // Posted by the controller only on a hidden → shown transition, so a
            // panel that merely regains key keeps the user's place.
            .onReceive(NotificationCenter.default.publisher(for: .ganchoPanelDidShow)) {
                notification in
                guard let window = notification.object as? NSWindow,
                    model.panel.isPanelWindow(window)
                else { return }
                panelOpenCount &+= 1
                model.refreshPasteTarget()
                Task { await refreshDeviceNames() }
                // Every open starts from the newest clip with the search field
                // focused, whatever rail or row the previous session ended on.
                // The interval closes on the next turn, after this frame commits.
                DispatchQueue.main.async { model.panel.notePanelDidAppear() }
                let refreshesStore = storeRefreshDeferred
                storeRefreshDeferred = false
                let resetsForFreshOpen = model.panel.freshOpen.consumeReset(
                    preservingEdit: peekIsEditingInline)
                // An unsaved inline edit survives a trip to another app.
                guard !peekIsEditingInline else {
                    _ = model.panel.consumePendingShortcutsOnShow()
                    Task {
                        if refreshesStore {
                            await search.refreshAfterStoreChange()
                        } else {
                            await search.refreshSourceApps()
                        }
                    }
                    return
                }
                var didResetSearchState = false
                if resetsForFreshOpen {
                    askTask?.cancel()
                    askTask = nil
                    isAsking = false
                    answer = nil
                    historyCursor = nil
                    searchHistory = []
                    recalledQuery = nil
                    model.activePanelQuery = ""
                    didResetSearchState = search.resetForFreshOpen()
                }
                showsStack = model.pasteStack.isRunActive
                railFocus = nil
                focus = model.isSyncOptInPromptPresented ? nil : .search
                search.followNewestClip()
                if model.panel.consumePendingShortcutsOnShow() {
                    openKeyboardShortcutsIfAllowed()
                }
                Task {
                    if refreshesStore {
                        await search.refreshAfterStoreChange()
                    } else {
                        await search.refreshSourceApps()
                        // Only a reset, last-used ordering, or Meaning search needs restarting;
                        // capture-ordered recents refresh on their own.
                        if didResetSearchState
                            || search.ordersByLastUsed
                            || (search.meaningEnabled && !ClipListShape.isBlank(search.query))
                        {
                            await search.refresh()
                        }
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .ganchoPanelDidHide)) {
                notification in
                guard let window = notification.object as? NSWindow,
                    model.panel.isPanelWindow(window)
                else { return }
                model.panel.freshOpen.noteHidden()
                search.cancelMeaningSearch()
                cancelPendingPaste()
                model.clipboardPastes.panelClosed()
                _ = model.panel.consumePendingShortcutsOnShow()
                showShortcuts = false
                showBoardPicker = false
                showFilterPopover = false
            }
    }

    var body: some View {
        // Keep lifecycle, surface, search updates, and sheets in separate expressions
        // so the panel type-checks in reasonable time.
        panelVisibilityContent
            .onReceive(NotificationCenter.default.publisher(for: .ganchoToggleShortcuts)) {
                notification in
                guard let window = notification.object as? NSWindow,
                    model.panel.isPanelWindow(window), model.panel.isVisible,
                    !peekIsEditingInline, !showBoardPicker, !showFilterPopover,
                    !model.isSyncOptInPromptPresented,
                    presentedSheet == nil, boardSheet == nil, boardPendingDeletion == nil
                else { return }
                toggleKeyboardShortcuts()
                (notification.userInfo?[KeyPanel.toggleRequestKey] as? ShortcutsToggleRequest)?
                    .handled = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .ganchoZoomTextSize)) {
                notification in
                guard let window = notification.object as? NSWindow,
                    model.panel.isPanelWindow(window), model.panel.isVisible,
                    !peekIsEditingInline, !showBoardPicker, !showFilterPopover, !showShortcuts,
                    !model.isSyncOptInPromptPresented,
                    presentedSheet == nil, boardSheet == nil, boardPendingDeletion == nil,
                    let request = notification.userInfo?[KeyPanel.zoomRequestKey]
                        as? PanelZoomRequest
                else { return }
                if let command = request.accept() { applyPanelZoom(command) }
            }
    }

    private func applyPanelZoom(_ command: PanelZoomCommand) {
        let current = PanelTextSize.resolved(panelTextSizeRaw)
        let next = current.applying(command)
        guard next != current else { return }
        model.panel.textSize = next
        panelTextSizeRaw = next.rawValue
    }

    @ViewBuilder private var panelSurface: some View {
        // ONE surface for list and peek. The peek opens BESIDE the list (not a
        // modal) and follows the selected clip, Quick-Look-style, but it is part
        // of the same panel: a hairline separates the panes, never a gap, and
        // the search row, the rail and the status footer span both.
        VStack(spacing: 0) {
            // Above the panes: the token completions drop over them.
            panelHeader.zIndex(1)
            HStack(alignment: .top, spacing: 0) {
                listColumn
                    .frame(minWidth: 360, idealWidth: 440, maxWidth: .infinity)
                if stackIsShown {
                    Divider()
                    PeekPasteStack(close: closeStack)
                        .frame(minWidth: 320, idealWidth: 400, maxWidth: .infinity)
                } else if let selected = search.selectedItem {
                    Divider()
                    peekColumn(for: selected)
                } else if showsFirstRunStage {
                    Divider()
                    PanelFirstRunStageView()
                        .frame(minWidth: 320, idealWidth: 400, maxWidth: .infinity)
                } else if let best = bestAlternative {
                    Divider()
                    PanelAlternativeStage(
                        result: best,
                        match: best.alternative.mode(in: search.searchMode).match(
                            for: search.query),
                        previewsHidden: model.previewsHidden
                    )
                    .frame(minWidth: 320, idealWidth: 400, maxWidth: .infinity)
                }
            }
            statusFooter
        }
        // Every modal layer (shortcut card, board picker, sync prompt) is
        // drawn INSIDE the glass and clipped to it. Applied outside, their dim
        // would paint the window's transparent shell — title-bar band and all
        // — and reveal an outline the panel never shows otherwise.
        .overlay {
            PanelShortcutsOverlay(isPresented: $showShortcuts, onDismiss: restoreFocusToSearch)
        }
        .overlay { boardPickerOverlay }
        .overlay { filterPopoverOverlay }
        .overlay { SyncOptInPrompt(openGeneration: panelOpenCount) }
        .overlay(alignment: .top) { uiTestMultiFileDropTarget }
        .clipShape(RoundedRectangle(cornerRadius: GanchoTokens.Radius.lg, style: .continuous))
        .ganchoSurface(radius: GanchoTokens.Radius.lg, level: .panel)
        .environment(
            \.ganchoOpaqueSurfaces, !PanelTranslucency.isEffective(enabled: translucentBackground)
        )
        // The glass IS the panel: it fills the window edge to edge, title-bar
        // band included, so there is no transparent ring for AppKit's window
        // outline to show through.
        .ignoresSafeArea()
        .frame(minWidth: 720, minHeight: 460)
        .background {
            #if DEBUG
                if CommandLine.arguments.contains("-opaque-panel-for-ui-test") {
                    GanchoTokens.Palette.surface(.panel)
                }
            #endif
        }
        .background { commandShortcutButtons }
        .animation(GanchoMotion.smooth(reduceMotion: reduceMotion), value: showShortcuts)
    }

    private var panelLifecycleContent: some View {
        panelSurface
            .task {
                await search.refresh()
                await search.refreshSourceApps()
            }
            .task { await model.refreshBoards() }
            .task { await refreshDeviceNames() }
            // Up here, not in the toolbar: its ViewThatFits remounts a variant when
            // the fit changes, which would cancel a refresh in flight.
            .task {
                let changes = model.storeChanges.subscribe()
                // A capture already moves `newest`, so it would recount twice.
                for await batch in StoreChangeCoalescer().batches(of: changes)
                where batch != [.captured] {
                    storeRevision &+= 1
                    // A hidden panel catches up when it next opens.
                    guard model.panel.isVisible else {
                        storeRefreshDeferred = true
                        continue
                    }
                    await search.refreshAfterStoreChange()
                    model.refreshUpNext()
                }
            }
            .task(id: alternativesKey) { await probeAlternatives() }
            .onDisappear {
                search.cancelMeaningSearch()
                cancelPendingPaste()
            }
    }

    private var panelOptionsContent: some View {
        panelLifecycleContent
            .onChange(of: search.meaningEnabled) { _, _ in Task { await search.refresh() } }
            // A stack queued later opens only when asked.
            .onChange(of: model.pasteStackEntries.isEmpty) { _, isEmpty in
                if isEmpty { showsStack = false }
            }
            .onChange(of: model.previewsHidden) { _, hidden in
                guard hidden else { return }
                model.panel.closeLargePreview()
                askTask?.cancel()
                isAsking = false
                answer = nil
            }
            .onChange(of: model.preferences.isPrivateModePaused) { _, paused in
                search.meaningAvailabilityChanged(!paused && model.intelligence.semanticSearch)
                search.cancelMeaningSearch()
                Task { await search.refresh() }
            }
            .onChange(of: model.intelligence.semanticSearch) { _, enabled in
                search.cancelMeaningSearch()
                search.meaningAvailabilityChanged(
                    enabled && !model.preferences.isPrivateModePaused)
                Task { await search.refresh() }
            }
            .onChange(of: search.mode) { _, _ in Task { await search.refresh() } }
            .onChange(of: search.deviceName) { _, _ in Task { await search.refresh() } }
            .onChange(of: search.createdBefore) { _, _ in Task { await search.refresh() } }
    }

    private var panelSearchContent: some View {
        panelOptionsContent
            .onChange(of: search.query) { _, newValue in
                if newValue.last?.isWhitespace == true { search.commitTokens(with: tokenParser) }
                // A new query invalidates a previous answer and drops rail focus
                // (you're typing in the search field again).
                askTask?.cancel()
                askTask = nil
                isAsking = false
                answer = nil
                railFocus = nil
                // Mirror the live query so a paste knows the search that led to it
                // Typing anything that isn't a recalled entry ends the
                // ⌘↑ recall session.
                model.activePanelQuery = newValue
                if newValue != recalledQuery {
                    historyCursor = nil
                    searchHistory = []
                    recalledQuery = nil
                }
                Task {
                    let interval = Signpost.queryToResults.begin()
                    await search.refresh()
                    Signpost.queryToResults.end(interval)
                }
            }
            .onChange(of: model.recentItems) { _, _ in
                Task {
                    await search.refreshSourceApps()
                    await search.refresh()
                }
            }
            // Keyed on the pending set, not on `recentItems`: a delete filters the
            // recent list synchronously, but an UNDO only schedules an async
            // refresh, so watching the list would reconcile on the way out and not
            // on the way back. This fires on both, synchronously, before the
            // refresh — the visible list is cached now, so without it a row lingers
            // for a store round trip and reads as "not deleted".
            .onChange(of: model.pendingDeletionIDs) { _, _ in
                search.reconcileVisible()
            }
            .onChange(of: search.selectedBoardID) { _, _ in
                Task { await search.refresh() }
            }
            .onChange(of: search.selectedSourceAppBundleID) { _, _ in
                Task { await search.refresh() }
            }
            // The kind filter narrows client-side, so regroup without a re-query.
            .onChange(of: search.kindFilter) { _, _ in Task { await search.refresh() } }
            .onChange(of: movePastedToTop) { _, enabled in
                search.ordersByLastUsed = enabled
                Task { await search.refresh() }
            }
    }

    private var sheetPresentations: PanelSheetPresentations {
        PanelSheetPresentations(
            boardSheetTitle: boardSheetTitle,
            boardSheetConfirm: boardSheetConfirm,
            boardSheetPresented: boardSheetPresented,
            boardNameField: $boardNameField,
            boardPendingDeletion: $boardPendingDeletion,
            presentedSheet: $presentedSheet,
            sheetDismissed: {
                sheetIsOnScreen = presentedSheet != nil
                presentNotSecretSheet()
            },
            commitBoardSheet: commitBoardSheet,
            deleteBoard: { board in
                Task {
                    // Leave the board only once it is actually gone. This
                    // used to clear first, so a failed delete dropped the
                    // panel on All clips with the board still in the rail —
                    // the same mismatch `LibraryView.deleteBoard` fixes.
                    // Clearing the id is itself what refreshes the list
                    // (the `onChange` above), so nothing else is needed.
                    let deleted = await model.deleteBoard(board)
                    if deleted, search.selectedBoardID == board.id {
                        search.selectedBoardID = nil
                    }
                }
            },
            pasteSnippet: { request, values, dates in
                model.pasteSnippet(request.snippet, values: values, dates: dates)
            },
            updateBoardIdentity: { board, colorHex, emoji in
                await model.updateBoardIdentity(board, colorHex: colorHex, emoji: emoji)
            },
            reviewSheet: reviewSheet)
    }

    private var panelSheetContent: some View {
        panelSearchContent.modifier(sheetPresentations)
    }

    private var notSecretDialogPending: AppModel.PendingNotSecret? {
        guard !sheetIsOnScreen, let pending = model.pendingNotSecret,
            pending.summaries.count <= 1
        else { return nil }
        return pending
    }

    /// A detached peek can start the flow while the panel shows another sheet, which
    /// may hold typed text: the checklist waits for that sheet to close.
    private func presentNotSecretSheet() {
        let showsChecklist = if case .notSecret = presentedSheet { true } else { false }
        if let pending = model.pendingNotSecret, pending.summaries.count >= 2 {
            guard showsChecklist || !sheetIsOnScreen else { return }
            presentedSheet = .notSecret(pending)
        } else if showsChecklist {
            presentedSheet = nil
        }
    }

    private var notSecretPresented: Binding<Bool> {
        Binding(
            get: { notSecretDialogPending != nil },
            set: { if !$0, notSecretDialogPending != nil { model.cancelPendingNotSecret() } })
    }

    private var panelDialogContent: some View {
        panelSheetContent
            .onChange(of: model.pendingNotSecret) { presentNotSecretSheet() }
            .onChange(of: presentedSheet?.id) { oldID, newID in
                if newID != nil { sheetIsOnScreen = true }
                guard let pending = model.pendingNotSecret,
                    oldID == PanelSheetPresentations.Sheet.notSecret(pending).id,
                    newID != oldID
                else { return }
                model.cancelPendingNotSecret()
            }
            .confirmationDialog(
                "Treat this clip as not a secret?",
                isPresented: notSecretPresented,
                presenting: notSecretDialogPending
            ) { pending in
                Button("Not a secret") {
                    Task {
                        await model.markNotSecret(
                            pending.item,
                            selectedGroupIDs: Set(pending.summaries.map(\.id)),
                            expectedContentHash: pending.contentHash)
                    }
                }
                .accessibilityIdentifier("not-secret-confirm")
                Button("Cancel", role: .cancel) { model.cancelPendingNotSecret() }
            } message: { pending in
                if pending.summaries.first?.allowsFragmentException == true {
                    Text(
                        "It will sync, and this value will be ignored in other clips too."
                    )
                } else {
                    Text("It will sync, and copies of the same text won’t be masked.")
                }
            }
    }

    private var panelContent: some View {
        panelDialogContent
            // Load the peek for the selected clip, keyed on its id and debounced:
            // arrowing fast cancels the in-flight load, so only the clip you land on
            // is read and rendered — keeps navigation responsive.
            .task(id: search.selectedItem.map(ClipContentVersion.init)) {
                try? await Task.sleep(for: .milliseconds(60))
                guard !Task.isCancelled else { return }
                let store = model.store
                await preview.load(
                    search.selectedItem,
                    loadMetadata: { id in try await store.item(id: id) },
                    loadContent: { id in try await store.content(for: id) })
            }
    }

    /// The three-key lesson fills the peek column of a first-run panel.
    private var showsFirstRunStage: Bool {
        PanelFirstRunStage.isShown(
            historyEmpty: historyIsEmpty, narrowed: isNarrowed,
            hasPastedBack: firstPasteBackAt != nil)
    }

    /// The stored total, not just the list: rows still loading must not flash
    /// the lesson over a non-empty history.
    private var historyIsEmpty: Bool { scopeCounts.total == 0 && search.filtered.isEmpty }

    private var isNarrowed: Bool { !ClipListShape.isBlank(search.query) || search.hasActiveFilter }

    /// A card over the list owns the keyboard, even while the search field still has it.
    private var blocksListKeys: Bool {
        showShortcuts || showFilterPopover || peekActionPanelIsOpen
            || model.isSyncOptInPromptPresented
    }

    /// The colour the ambient wash takes: an image's average, otherwise the
    /// kind's tint; nil when the wash is off, legibility settings veto it, or
    /// the clip is masked.
    private var ambientTint: Color? {
        guard
            PanelAmbientTint.isShown(
                enabled: ambientTintEnabled, reduceTransparency: reduceTransparency,
                increasedContrast: contrast == .increased),
            let selected = search.selectedItem,
            PanelAmbientTint.washes(
                masked: ClipSafePresentation.requiresMasking(selected),
                privateMode: model.previewsHidden)
        else { return nil }
        // Past the mask veto, an image may lend its own colour.
        if selected.kind == .image, let accent = model.thumbnails.cachedAccent(for: selected) {
            return accent.color
        }
        return GanchoTokens.Palette.kindTint(for: selected.kind)
    }

    /// A soft field of the tint behind the peek, heaviest at its top-left
    /// corner, where it peaks at the token opacity.
    @ViewBuilder private var ambientWash: some View {
        if let tint = ambientTint {
            MeshGradient(
                width: 3, height: 3,
                points: [
                    [0, 0], [0.5, 0], [1, 0],
                    [0, 0.5], [0.5, 0.5], [1, 0.5],
                    [0, 1], [0.5, 1], [1, 1]
                ],
                colors: [
                    tint, tint.opacity(0.35), .clear,
                    tint.opacity(0.3), .clear, tint.opacity(0.2),
                    .clear, tint.opacity(0.25), tint.opacity(0.7)
                ]
            )
            .opacity(PanelAmbientTint.opacity(dark: colorScheme == .dark))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .transition(.opacity)
        }
    }

    /// A DEBUG-only, launch-argument-gated real drop destination. It exercises
    /// the same pasteboard handoff as another app without making the UI test
    /// drag across arbitrary windows on the developer's desktop.
    @ViewBuilder private var uiTestMultiFileDropTarget: some View {
        #if DEBUG
            if CommandLine.arguments.contains("-show-multi-file-drop-target") {
                VStack(spacing: GanchoTokens.Spacing.xxs) {
                    Image(systemName: "tray.and.arrow.down.fill")
                        .panelFont(.title2)
                    Text(
                        verbatim: uiTestStartedFileCount == 0
                            ? "Drag files here"
                            : "\(uiTestStartedFileCount) file items"
                    )
                    .panelFont(.caption, .semibold)
                }
                .foregroundStyle(GanchoTokens.Palette.ink2)
                .frame(width: 180, height: 76)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                .overlay {
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(
                            GanchoTokens.Palette.ink2,
                            style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                }
                .padding(GanchoTokens.Spacing.lg)
                .onReceive(
                    NotificationCenter.default.publisher(for: .uiTestMultiFileDragPrepared)
                ) { notification in
                    uiTestPreparedFileCount = notification.object as? Int ?? 0
                }
                .onReceive(
                    NotificationCenter.default.publisher(for: .uiTestMultiFileDragStarted)
                ) { notification in
                    uiTestStartedFileCount = notification.object as? Int ?? 0
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    Text(
                        verbatim:
                            "Multi-file drag probe, prepared \(uiTestPreparedFileCount), pasteboard \(uiTestStartedFileCount)"
                    )
                )
                .accessibilityIdentifier("multi-file-drop-target")
            }
        #endif
    }

    /// Search, then one rail (boards · types · apps · save filter), across the
    /// whole panel. The search field owns the panel's keyboard handling.
    private var panelHeader: some View {
        @Bindable var search = search
        return VStack(spacing: 0) {
            SearchField(
                "Search your clipboard", text: $search.query, style: .bare, glyph: .mark,
                hidesPreviews: model.previewsHidden, focus: $focus, equals: .search
            ) {
                SearchTokenChips(search: search)
            } trailing: {
                SearchModeChip(search: search)
            }
            .background { WindowDragArea() }
            .onKeyPress(.tab, phases: .down) { press in
                // ⇧Tab keeps moving focus backwards.
                guard press.modifiers.isDisjoint(with: [.shift, .command, .option, .control])
                else { return .ignored }
                if search.complete(with: tokenParser) { return .handled }
                guard !blocksListKeys else { return .ignored }
                return handleNav(.focusRail)
            }
            .onKeyPress(.downArrow, phases: [.down, .repeat]) { press in
                if blocksListKeys { return .handled }
                if railFocus == nil, press.modifiers.contains(.shift),
                    !press.modifiers.contains(.command)
                {
                    return extendSelection(by: 1)
                }
                // ↓ from an empty result takes the best alternative.
                if press.modifiers.isDisjoint(with: [.command, .shift, .option, .control]),
                    railFocus == nil, let best = bestAlternative
                {
                    search.apply(best.alternative)
                    return .handled
                }
                return press.modifiers.contains(.command)
                    ? recallSearch(.newer) : handleNav(.down)
            }
            .onKeyPress(.upArrow, phases: [.down, .repeat]) { press in
                if blocksListKeys { return .handled }
                // Plain ↑↓ navigate the list (and must keep key-repeat);
                // ⌘↑/⌘↓ cycle recent searches, shell-style.
                if railFocus == nil, press.modifiers.contains(.shift),
                    !press.modifiers.contains(.command)
                {
                    return extendSelection(by: -1)
                }
                return press.modifiers.contains(.command)
                    ? recallSearch(.older) : handleNav(.up)
            }
            .onKeyPress(.leftArrow) { handleNav(.left) }
            .onKeyPress(.rightArrow) { handleNav(.right) }
            .onKeyPress(.space, phases: .down) { _ in
                // In a rail, Space toggles the focused chip (and won't type a
                // space); in the list it falls through to the search field.
                guard railFocus != nil else { return .ignored }
                return handleNav(.toggle)
            }
            .onKeyPress(.return, phases: .down) { press in
                if blocksListKeys { return .handled }
                // In a rail, Enter toggles the focused chip. ⌥⌘Return enqueues
                // the selection onto the paste stack. Otherwise an exact
                // keyword match takes Enter (you typed the snippet shortcut on
                // purpose); else Enter pastes the selection (⌥Return = plain).
                if railFocus != nil { return handleNav(.toggle) }
                // Plain Return belongs to the stack while the peek shows it.
                if stackIsShown,
                    press.modifiers.isDisjoint(with: [.command, .option, .shift, .control])
                {
                    model.pasteNextFromStack()
                    return .handled
                }
                // ⌥⌘Return with a selection queues it (never from stale rows);
                // with none it falls through to the snippet/plain paste below.
                if press.modifiers.contains(.command), press.modifiers.contains(.option),
                    !search.selectedItems.isEmpty
                {
                    if search.hasCurrentResults { model.pushToStack(search.selectedItems) }
                    return .handled
                }
                if press.modifiers.contains(.command), !press.modifiers.contains(.option),
                    !press.modifiers.contains(.shift), let upNext = visibleUpNext
                {
                    model.paste(upNext.item)
                    return .handled
                }
                pasteSelected(
                    plain: press.modifiers.contains(.option), includingSnippet: true)
                return .handled
            }
            .onKeyPress(.escape) {
                handleEscape()
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "a"), phases: .down) { press in
                // ⌘A select-all: a menu-bar agent has no Edit menu to bind it,
                // so route selectAll: down the responder chain to the field.
                guard press.modifiers.contains(.command) else { return .ignored }
                NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                return .handled
            }
            .onKeyPress(characters: .decimalDigits, phases: .down) { press in
                guard !blocksListKeys,
                    press.modifiers.contains(.command),
                    let digit = Int(press.characters), (1...9).contains(digit),
                    search.hasCurrentResults, search.filtered.indices.contains(digit - 1)
                else { return .ignored }
                model.paste(search.filtered[digit - 1])
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "j"), phases: .down) { press in
                guard !blocksListKeys,
                    press.modifiers.contains(.command), search.selectedItem != nil
                else { return .ignored }
                showContext()
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "p"), phases: .down) { press in
                guard !blocksListKeys,
                    press.modifiers.contains(.command),
                    let item = search.selectedItem
                else { return .ignored }
                search.endNewestFollow()
                model.togglePin(item)
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "sS"), phases: .down) { press in
                guard !blocksListKeys,
                    press.modifiers.contains(.command)
                else {
                    return .ignored
                }
                // ⇧⌘S saves the field's mode and filters; ⌘S keeps making a snippet.
                if press.modifiers.contains(.shift) {
                    guard model.fullStore != nil else { return .ignored }
                    presentedSheet = .savedFilter(search.savedRule(named: ""))
                    return .handled
                }
                guard let item = search.selectedItem else { return .ignored }
                search.endNewestFollow()
                model.promoteToSnippet(item)
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "bB"), phases: .down) { press in
                // ⌘B opens the board picker for the selection; ⇧⌘B repeats
                // the last board (curate many clips into one board fast).
                guard !blocksListKeys,
                    press.modifiers.contains(.command),
                    !search.selectedItems.isEmpty
                else { return .ignored }
                search.endNewestFollow()
                if press.modifiers.contains(.shift) {
                    model.assignToLastBoard(search.selectedItems)
                } else {
                    presentBoardPicker()
                }
                return .handled
            }
            .overlay(alignment: .topLeading) {
                if focus == .search, !tokenCompletions.isEmpty {
                    SearchTokenPopover(completions: tokenCompletions, hint: tokenHint)
                        .padding(.leading, GanchoTokens.Spacing.sm)
                        .offset(y: 44)
                }
            }
            .zIndex(1)

            Divider()
            if search.isShowingContext {
                PanelContextHeader()
            } else {
                panelToolbar
            }
            Divider()
        }
    }

    /// The history list under the header: the situational banners and the
    /// rows. The peek lives in a sibling column (see `panelSurface`).
    private var listColumn: some View {
        VStack(
            spacing: effectiveDensity == .compact
                ? GanchoTokens.Spacing.xxs : GanchoTokens.Spacing.xs
        ) {
            selectionContextBar

            if let notice = capturePresentation.notice {
                PanelCaptureNoticeView(
                    notice: notice, preferences: model.preferences,
                    privateModeShortcut: privateModeShortcut,
                    sharingApp: model.sharingAppName, previewsHidden: model.previewsHidden,
                    perform: handleCaptureAction)
            }

            if let snippetMatch = search.snippetMatch {
                snippetBanner(snippetMatch)
            }

            // An answer quotes clips, so it hides with the previews.
            if model.askAvailable, !model.previewsHidden, !ClipListShape.isBlank(search.query),
                !search.isShowingContext
            {
                askRow
            }

            if search.searchMode == .meaning, model.intelligence.semanticSearch,
                !model.preferences.isPrivateModePaused, !search.isShowingContext
            {
                MeaningSearchControls(search: search)
            }

            if let upNext = visibleUpNext {
                PanelUpNextSlot(
                    slot: upNext, appName: model.pasteTarget.appName ?? upNext.targetBundleID
                ) { model.paste(upNext.item) }
            }

            PanelResultsView(
                query: search.query,
                hasActiveFilter: search.hasActiveFilter,
                firstRunHint: firstRunCaptureHint,
                isGroupedView: search.isGroupedView,
                groups: search.groups,
                items: search.filtered,
                searchFailure: search.searchFailure,
                isSearching: search.isSearching,
                retrySearch: { Task { await search.refresh() } },
                searchMode: search.searchMode,
                alternatives: currentAlternatives,
                offersMeaningSuggestion: PanelMeaningSuggestion(
                    resultCount: search.filtered.count,
                    query: search.query,
                    mode: search.searchMode,
                    meaningAvailable: meaningAvailable,
                    isShowingContext: search.isShowingContext,
                    isSearching: search.isSearching,
                    hasFailure: search.searchFailure != nil
                ).isOffered,
                scopeName: selectedBoardName,
                applyAlternative: { search.apply($0) },
                isPrivateMode: model.preferences.isPrivateModePaused,
                isContext: search.isShowingContext,
                selectedID: search.selectedItem?.id,
                layout: layout,
                density: effectiveDensity,
                columns: galleryColumns,
                onColumnsChange: { galleryColumns = $0 },
                clearFilters: { search.clearFilters() },
                importHistory: { presentedSheet = .importHistory },
                onUserScroll: { search.endNewestFollow() },
                row: { item in clipRow(item: item) })
        }
        .padding(.top, GanchoTokens.Spacing.xxs)
    }

    /// One row that never wraps: boards as text tabs in their own scroll,
    /// paired with a single filter dropdown on the trailing edge.
    private var panelToolbar: some View {
        HStack(spacing: 2) {
            boardRail.frame(minWidth: 80)
            Rectangle().fill(GanchoTokens.Palette.hairline)
                .frame(width: 1, height: 14)
                .padding(.horizontal, 6)
            PanelFilterMenu(
                search: search,
                isOpen: showFilterPopover,
                isFocused: railFocus == .filters,
                railScale: railScale,
                onToggle: toggleFilterPopover
            )
            .disabled(filterPopoverIsBlocked)
        }
        .padding(.horizontal, GanchoTokens.Spacing.sm)
        .frame(height: 38 * railScale)
        .background { WindowDragArea() }
    }

    private var meaningAvailable: Bool {
        model.intelligence.semanticSearch && !model.preferences.isPrivateModePaused
    }

    private var railScale: CGFloat { PanelTextSize.resolved(panelTextSizeRaw).scale }

    /// I only reaches the peek once it owns the keyboard.
    private var offersEyedropper: Bool {
        guard focus == .peek, let item = search.selectedItem, item.kind == .image else {
            return false
        }
        let masked: Bool = ClipSafePresentation.requiresMasking(item)
        return !masked && !model.previewsHidden
    }

    /// Sync state, capture state and the shortcut hints, under BOTH panes.
    private var statusFooter: some View {
        PanelStatusFooter(
            syncStatus: model.syncStatus,
            chip: model.captureChip(frontApp: model.pasteTarget.appName),
            privateModeStart: model.preferences.privateModeStartedAt,
            privateModeShortcut: privateModeShortcut,
            awaitsFirstCopy: PanelFirstRunStage.awaitsFirstCopy(
                historyEmpty: historyIsEmpty, narrowed: isNarrowed),
            alternativeHint: bestAlternative?.alternative.footerHint,
            offersEyedropper: offersEyedropper,
            state: .resolve(
                actionPanelIsOpen: peekActionPanelIsOpen, stackIsOpen: stackIsShown,
                historyEmpty: historyIsEmpty, narrowed: isNarrowed,
                listIsEmpty: search.filtered.isEmpty && !search.isSearching
                    && search.searchFailure == nil),
            hasPasteStackEntries: !model.pasteStackEntries.isEmpty,
            stackIsOpen: stackBinding,
            showKeyboardShortcuts: { toggleKeyboardShortcuts() }
        )
        .onReceive(
            NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .receive(on: DispatchQueue.main)
        ) { _ in
            privateModeShortcut =
                KeyboardShortcuts.getShortcut(for: .togglePrivateMode)?.description
        }
    }

    /// Appears only for a batch, keeping single-selection navigation visually
    /// unchanged while making the available group operations explicit.
    @ViewBuilder private var selectionContextBar: some View {
        if search.selectionCount > 1 {
            PanelSelectionContextBar(
                selectionCount: search.selectionCount,
                copyCombined: {
                    presentedSheet = .combinedText(
                        CombinedTextSelection(ids: search.selectedItems.map(\.id)))
                },
                prepareAIContext: {
                    presentedSheet = .aiContext(
                        CombinedTextSelection(ids: search.selectedItems.map(\.id)))
                },
                addToStack: { model.pushToStack(search.selectedItems) },
                addToBoard: presentBoardPicker,
                delete: { model.delete(search.selectedItems) },
                clear: { search.clearSelection() }
            )
            .transition(
                GanchoMotion.travel(
                    .opacity.combined(with: .move(edge: .top)), reduceMotion: reduceMotion))
        }
    }

    /// A rail control: its name for the tooltip and VoiceOver, and whether it
    /// is the active one.
    private func railButton<Label: View>(
        _ title: Text, isActive: Bool, identifier: String, action: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Button {
            railFocus = nil
            action()
        } label: {
            label()
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
        .accessibilityValue(isActive ? Text("Selected") : Text("Not selected"))
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private var railShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
    }

    /// A rail tab: ink on the selection wash when active, quiet ink on nothing
    /// at rest. A lone glyph gets a square-ish tab; `padded` is for text.
    private func railTab<Content: View>(
        isActive: Bool, isFocused: Bool, padded: Bool = false,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .panelFont(.subheadline, isActive ? .medium : .regular)
            .lineLimit(1)
            .padding(.horizontal, padded ? 9 : 0)
            .frame(minWidth: 26 * railScale)
            .frame(height: 24 * railScale)
            .ganchoTab(selected: isActive, idle: GanchoTokens.Palette.ink2, in: railShape)
            .overlay(railRing(isFocused))
            .contentShape(railShape)
    }

    /// The keyboard-focus ring for a rail tab (filters + boards): 2 pt in the
    /// ink, 2 pt outside the tab, so it never reads as the active fill.
    private func railRing(_ focused: Bool) -> some View {
        railShape
            .stroke(
                focused ? AnyShapeStyle(GanchoTokens.Palette.ink2) : AnyShapeStyle(.clear),
                lineWidth: GanchoTokens.Stroke.focus
            )
            .padding(-GanchoTokens.Stroke.focus * 1.5)
    }

    /// The boards: All · Favorites · user boards · New board, each a name and
    /// its clip count. They scroll sideways and never wrap.
    private var boardRail: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    railButton(
                        scopeTitle(Text("All clips"), count: scopeCounts.total),
                        isActive: search.selectedBoardID == nil, identifier: "board-all"
                    ) {
                        search.selectedBoardID = nil
                    } label: {
                        boardTab(
                            Text("All"), count: scopeCounts.total,
                            isActive: search.selectedBoardID == nil,
                            isFocused: railFocus == .boards(0)
                        ) { EmptyView() }
                    }
                    .id(Self.allClipsRailID)
                    ForEach(Array(model.boards.enumerated()), id: \.element.id) { index, board in
                        boardChip(board, index: index)
                    }
                    Button {
                        railFocus = nil
                        boardNameField = ""
                        boardSheet = .new
                    } label: {
                        railTab(isActive: false, isFocused: railFocus == .newBoard) {
                            Image(systemName: "plus")
                        }
                    }
                    .buttonStyle(.plain)
                    .help("New board…")
                    .accessibilityLabel(Text("New board…"))
                    .accessibilityIdentifier("board-new")
                    .id(Self.newBoardRailID)
                }
                // Room for the focus ring outside the tabs.
                .padding(GanchoTokens.Stroke.focus * 2)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("board-rail")
            .animation(
                GanchoMotion.quick(reduceMotion: reduceMotion),
                value: search.selectedBoardID
            )
            .task(
                id: PanelScopeCountsKey(
                    boardIDs: model.boards.map(\.id), newest: model.recentItems.first?.id,
                    recentCount: model.recentItems.count, storeRevision: storeRevision,
                    pendingDeletions: model.pendingDeletionIDs, opened: panelOpenCount)
            ) {
                let counts = await model.scopeCounts()
                guard !Task.isCancelled else { return }
                scopeCounts = counts
            }
            .onChange(of: railFocus) { _, focused in
                if focused == .newBoard { proxy.scrollTo(Self.newBoardRailID) }
                if case .boards = focused { scrollToActiveBoard(proxy) }
                announceRail(focused)
            }
            // ⌘[ and ⌘] switch boards with no rail control focused.
            .onChange(of: search.selectedBoardID) { scrollToActiveBoard(proxy) }
        }
    }

    private func scrollToActiveBoard(_ proxy: ScrollViewProxy) {
        if let board = search.selectedBoardID {
            proxy.scrollTo(board)
        } else {
            proxy.scrollTo(Self.allClipsRailID)
        }
    }

    /// The rail's ring never moves VoiceOver's cursor, so it is spoken.
    private func announceRail(_ focused: RailFocus?) {
        let locale = AppLanguage.current.resolvedLocale
        let spoken: String
        switch focused {
        case .boards(0): spoken = LocalizedStringResource("All clips").string(in: locale)
        case .boards(let slot):
            guard model.boards.indices.contains(slot - 1) else { return }
            spoken = model.boards[slot - 1].displayName
        case .newBoard: spoken = LocalizedStringResource("New board…").string(in: locale)
        case .filters: spoken = LocalizedStringResource("Filter clips").string(in: locale)
        case nil: return
        }
        AccessibilityNotification.Announcement(spoken).post()
    }

    private static let allClipsRailID = "board-all"
    private static let newBoardRailID = "board-new"

    /// A scope's name with its clip total (`All clips · 128`); the bare name
    /// until the count loads.
    private func scopeTitle(_ title: Text, count: Int?) -> Text {
        guard let count else { return title }
        return Text("\(title) · \(count)")
    }

    /// A board's tab: its mark, its name and its count in the data face.
    private func boardTab<Mark: View>(
        _ name: Text, count: Int?, isActive: Bool, isFocused: Bool,
        @ViewBuilder mark: () -> Mark
    ) -> some View {
        railTab(isActive: isActive, isFocused: isFocused, padded: true) {
            HStack(spacing: 6) {
                mark()
                // Truncate rather than widen the rail; `.help` has the full name.
                name
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                    .frame(maxWidth: 120, alignment: .leading)
                if let count {
                    Text(verbatim: "\(count)")
                        .panelFont(size: 11, design: .monospaced)
                        .foregroundStyle(
                            isActive ? GanchoTokens.Palette.ink2 : GanchoTokens.Palette.ink3
                        )
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
    }

    private func boardChip(_ board: Pinboard, index: Int) -> some View {
        let isActive = search.selectedBoardID == board.id
        let count = scopeCounts.boards[board.id]
        return railButton(
            scopeTitle(board.displayTitle, count: count), isActive: isActive,
            identifier: "board-\(board.id.uuidString)"
        ) {
            search.selectedBoardID = board.id
        } label: {
            boardTab(
                board.displayTitle, count: count, isActive: isActive,
                isFocused: railFocus == .boards(index + 1)
            ) {
                if board.isSystem {
                    Image(systemName: board.sfSymbol).panelFont(size: 11, .medium)
                } else {
                    BoardIdentityMark(board: board, size: 11)
                }
            }
            .boardDropTarget(board, ring: railShape)
        }
        .contextMenu {
            if !board.isSystem {
                Button("Customize board…") {
                    // Context-menu views can outlive an async model refresh.
                    // Resolve the latest value by id so a second edit starts
                    // from the durable metadata, not the old menu's snapshot.
                    let current = model.boards.first { $0.id == board.id } ?? board
                    presentedSheet = .boardAppearance(current)
                }
                Button("Rename board…") {
                    boardNameField = board.name
                    boardSheet = .rename(board)
                }
                Button("Delete board", role: .destructive) {
                    boardPendingDeletion = board
                }
            }
        }
    }

    private var boardSheetPresented: Binding<Bool> {
        Binding(get: { boardSheet != nil }, set: { if !$0 { boardSheet = nil } })
    }

    private var boardSheetTitle: LocalizedStringKey {
        if case .rename = boardSheet { return "Rename board" }
        return "New board"
    }

    private var boardSheetConfirm: LocalizedStringKey {
        if case .rename = boardSheet { return "Rename" }
        return "Create"
    }

    private func commitBoardSheet() {
        guard let name = BoardsController.boardName(boardNameField) else { return }
        switch boardSheet {
        case .new:
            Task { await model.createBoard(named: name) }
        case .newForClip(let clip):
            Task { await model.createBoard(named: name, assigning: clip) }
        case .rename(let board): Task { await model.renameBoard(board, name: name) }
        case nil: break
        }
        boardSheet = nil
    }

    /// "Ask your clipboard": a one-tap button to answer the typed query from
    /// history, the spinner while it runs, and the grounded answer card.
    @ViewBuilder private var askRow: some View {
        if isAsking {
            Label("Thinking…", systemImage: "sparkles")
                .panelFont(.caption).foregroundStyle(.secondary)
                .symbolEffect(.pulse, options: .repeating)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, GanchoTokens.Spacing.xs)
        } else if let answer {
            answerCard(answer)
        } else {
            Button {
                runAsk()
            } label: {
                Label("Ask Gancho", systemImage: "sparkles")
                    .panelFont(.caption, .medium)
                    .padding(.horizontal, GanchoTokens.Spacing.sm)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        GanchoTokens.Palette.controlFill,
                        in: RoundedRectangle(
                            cornerRadius: GanchoTokens.Radius.md, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, GanchoTokens.Spacing.xxs)
            .accessibilityIdentifier("ask-clipboard")
        }
    }

    private func answerCard(_ answer: AppModel.ClipboardAnswer) -> some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xxs) {
            HStack {
                Label("Answer", systemImage: "sparkles").panelFont(.caption, .semibold)
                Spacer()
                Button {
                    self.answer = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain).foregroundStyle(.tertiary)
                .help(Text("Dismiss"))
                .accessibilityLabel(Text("Dismiss"))
            }
            ScrollView {
                Text(answer.answer)
                    .panelFont(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 120)
            if !answer.sources.isEmpty {
                Text("Sources").panelFont(.caption2).foregroundStyle(.secondary)
                ForEach(answer.sources.prefix(4)) { clip in
                    Button {
                        model.paste(clip)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: clip.kind.symbolName)
                                .panelFont(.caption2)
                                .foregroundStyle(GanchoTokens.Palette.kindTint(for: clip.kind))
                            Text(clip.preview).panelFont(.caption).lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
        }
        .padding(GanchoTokens.Spacing.sm)
        .background(
            GanchoTokens.Palette.controlFill,
            in: RoundedRectangle(cornerRadius: GanchoTokens.Radius.md, style: .continuous)
        )
        .padding(.horizontal, GanchoTokens.Spacing.xxs)
    }

    private func runAsk() {
        let question = search.query
        askTask?.cancel()
        answer = nil
        isAsking = true
        askTask = Task { @MainActor in
            let result = await model.askClipboard(question)
            guard !Task.isCancelled, search.query == question else { return }
            isAsking = false
            answer = result
            askTask = nil
        }
    }

    /// One clip row with its shared interactions — used by both the flat
    /// (search/board) and date-grouped (recent) layouts.
    private func clipRow(item: ClipItem) -> some View {
        row(for: item)
            .id(item.id)
            // Every row is a drag source into other apps.
            // Sensitive clips are excluded inside the modifier.
            .clipDragSource(
                item,
                selectedItems: search.selectedItems,
                select: { toggling in select(item, toggling: toggling) },
                doubleClick: { model.paste(item) }
            )
            // Load this image's thumbnail once it scrolls into view (LazyVStack
            // builds only visible rows — the view-level virtual scrolling).
            .task(id: ClipContentVersion(item)) { await model.thumbnails.ensureLoaded(item) }
            // Pull the next page when this row is near the end (infinite scroll).
            .onAppear {
                guard let index = search.visibleIndex(of: item.id) else { return }
                Task { await search.loadMoreIfNeeded(index) }
            }
            // Select immediately, but use macOS's click count for activation.
            // Competing SwiftUI single/double recognizers can lose the second
            // tap even when AppKit has delivered a native double-click.
            .simultaneousGesture(
                TapGesture().onEnded {
                    if let event = NSApp.currentEvent, event.type == .leftMouseUp,
                        event.clickCount == 2
                    {
                        model.paste(item)
                    } else {
                        select(item, toggling: NSEvent.modifierFlags.contains(.command))
                    }
                }
            )
            .contextMenu { contextMenu(for: item) }
    }

    private func reviewSheet(_ sheet: PanelSheetPresentations.Sheet) -> AnyView {
        switch sheet {
        case .combinedText(let selection):
            AnyView(CombinedTextReview(ids: selection.ids).environment(model))
        case .aiContext(let selection):
            AnyView(SelectedContextReview(ids: selection.ids).environment(model))
        case .savedFilter(let rule):
            AnyView(
                SavedFilterEditor(rule: rule, boards: model.boards) {
                    await model.savedFilters.save($0)
                })
        case .notSecret(let pending):
            AnyView(
                NotSecretSelectionSheet(
                    pending: pending,
                    onConfirm: { selectedIDs in
                        await model.markNotSecret(
                            pending.item,
                            selectedGroupIDs: selectedIDs,
                            expectedContentHash: pending.contentHash)
                    },
                    onCancel: { model.cancelPendingNotSecret() }))
        case .importHistory:
            AnyView(MigrationImportView().environment(model))
        case .snippet, .boardAppearance:
            AnyView(EmptyView())
        }
    }

    // MARK: - Board picker

    /// The picker's field takes the keyboard; closing it returns focus to
    /// whichever pane opened it.
    private func presentBoardPicker() {
        search.endNewestFollow()
        boardPickerReturnFocus = focus ?? .search
        focus = nil
        showBoardPicker = true
    }

    @ViewBuilder private var boardPickerOverlay: some View {
        if showBoardPicker, !search.selectedItems.isEmpty {
            PanelBoardPicker(items: search.selectedItems) {
                showBoardPicker = false
                focus = boardPickerReturnFocus
            }
            .transition(.opacity)
        }
    }

    // MARK: - Filter popover

    private func toggleFilterPopover() {
        if showFilterPopover {
            closeFilterPopover()
        } else {
            openFilterPopover()
        }
    }

    /// Another surface owns the keyboard: the popover neither opens over it nor
    /// takes focus back from it.
    private var filterPopoverIsBlocked: Bool {
        peekIsEditingInline || peekActionPanelIsOpen || showBoardPicker
            || model.isSyncOptInPromptPresented
            || presentedSheet != nil || boardSheet != nil || boardPendingDeletion != nil
    }

    private func openFilterPopover() {
        guard !showFilterPopover, !search.isShowingContext, !filterPopoverIsBlocked
        else { return }
        search.endNewestFollow()
        railFocus = nil
        filterPopoverReturnFocus = focus ?? .search
        focus = nil
        showShortcuts = false
        showFilterPopover = true
    }

    private func closeFilterPopover() {
        guard showFilterPopover else { return }
        showFilterPopover = false
        Task { @MainActor in
            await Task.yield()
            guard focus == nil, model.panel.isVisible, !showFilterPopover, !showShortcuts,
                !filterPopoverIsBlocked
            else { return }
            focus = filterPopoverReturnFocus
        }
    }

    @ViewBuilder private var filterPopoverOverlay: some View {
        if showFilterPopover {
            ZStack(alignment: .topTrailing) {
                Color.black.opacity(colorScheme == .dark ? 0.18 : 0.06)
                    .contentShape(.rect)
                    .onTapGesture { closeFilterPopover() }
                    .accessibilityHidden(true)
                PanelFilterPopover(
                    search: search,
                    scopeCounts: scopeCounts,
                    showsMeaning: meaningAvailable,
                    canSaveFilter: model.fullStore != nil,
                    onSaveFilter: {
                        presentedSheet = .savedFilter(search.savedRule(named: ""))
                    },
                    onClose: { closeFilterPopover() }
                )
                .padding(.top, 92 * railScale)
                .padding(.trailing, GanchoTokens.Spacing.sm)
            }
            .transition(.opacity)
        }
    }

    // MARK: - Filter tokens

    private var tokenParser: SearchTokenParser {
        let apps = search.sourceApps.map {
            SearchTokenCandidate(
                title: SourceApp.displayName(forBundleID: $0.bundleID), value: $0.bundleID)
        }
        let boards = model.boards.filter { !$0.isSystem }.map {
            SearchTokenCandidate(title: $0.displayName, value: $0.id.uuidString)
        }
        let devices = deviceNames.map { SearchTokenCandidate(title: $0, value: $0) }
        return SearchTokenParser(candidates: { key in
            switch key {
            case .app: apps
            case .board: boards
            case .device: devices
            case .type, .before: []
            }
        })
    }

    private var tokenCompletions: [SearchTokenCompletion] {
        tokenParser.completions(for: search.query)
    }

    /// The choices a key offers, shown next to it in the popover.
    private func tokenHint(_ key: SearchTokenKey) -> String {
        switch key {
        case .before: AppLanguage.localizedString("today · 7d · a date")
        case .type: SearchTokenParser.typeCandidates.map(\.title).joined(separator: " · ")
        default:
            tokenParser.completions(for: key.spelling).prefix(3).compactMap {
                if case .value(_, let candidate) = $0 { candidate.title } else { nil }
            }.joined(separator: " · ")
        }
    }

    private var currentAlternatives: [PanelAlternativeResult] {
        alternativesKeyFound == alternativesKey ? alternatives : []
    }

    private var bestAlternative: PanelAlternativeResult? {
        search.filtered.isEmpty ? PanelAlternativeResult.best(of: currentAlternatives) : nil
    }

    private var selectedBoardName: String? {
        guard let board = model.boards.first(where: { $0.id == search.selectedBoardID }) else {
            return nil
        }
        return board.displayName
    }

    private var alternativesKey: PanelAlternativesKey {
        PanelAlternativesKey(
            query: search.query, mode: search.searchMode, boardID: search.selectedBoardID,
            kind: search.kindFilter, app: search.selectedSourceAppBundleID,
            device: search.deviceName, before: search.createdBefore,
            isEmpty: search.filtered.isEmpty,
            meaningIsLoading: search.meaning.status == .loading,
            searchFailure: search.searchFailure,
            isSearching: search.isSearching)
    }

    /// Debounced like a keystroke: only a query that stays empty is probed.
    private func probeAlternatives() async {
        let key = alternativesKey
        alternatives = []
        guard !search.isSearching, search.searchFailure == nil, search.filtered.isEmpty,
            !ClipListShape.isBlank(search.query),
            search.meaning.status != .loading
        else { return }
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled else { return }
        let found = await search.probeAlternatives(
            meaningAvailable: model.intelligence.semanticSearch
                && !model.preferences.isPrivateModePaused)
        guard !Task.isCancelled else { return }
        alternatives = found
        alternativesKeyFound = key
    }

    private func refreshDeviceNames() async {
        deviceNames = (try? await model.fullStore?.deviceNames(limit: 8)) ?? []
    }

    // MARK: - Capture notice

    /// Resolves the platform monitor into the pure, tested product policy used
    /// by both the capture banner and footer indicator.
    private var capturePresentation: PanelCapturePresentation {
        #if DEBUG
            // Screenshot fixtures run on a synthetic in-memory store with
            // capture stopped (the real clipboard is never read); each flag
            // hides only that expected notice. Production builds ignore them.
            let suppressExpectedEphemeralNotice =
                CommandLine.arguments.contains("-suppress-storage-notice-for-ui-test")
            let suppressExpectedPausedNotice =
                CommandLine.arguments.contains("-suppress-paused-notice-for-ui-test")
        #else
            let suppressExpectedEphemeralNotice = false
            let suppressExpectedPausedNotice = false
        #endif
        return PanelCapturePresentation.resolve(
            storageIsEphemeral: model.storageIsEphemeral,
            suppressExpectedEphemeralNotice: suppressExpectedEphemeralNotice,
            suppressExpectedPausedNotice: suppressExpectedPausedNotice,
            privateModeEnabled: model.preferences.isPrivateModePaused,
            runtimeStatus: model.monitorStatus.panelCaptureRuntimeStatus,
            screenShareDetected: model.sharingAppName != nil)
    }

    private func handleCaptureAction(_ action: PanelCaptureAction) {
        switch action {
        case .resumePrivateMode: model.togglePrivateMode()
        case .resumeCapture: model.togglePause()
        case .openPermissionSettings: model.permissionWindow.show(model: model)
        case .showPreviewsWhileSharing: model.showPreviewsWhileSharing()
        }
    }

    /// The first-run empty-state hint. Normally "⌘C to start", but when capture
    /// is actually blocked it names the cause instead of misleading the user into
    /// thinking a copy will land (the banner above offers the one-tap fix).
    private var firstRunCaptureHint: LocalizedStringKey? {
        switch capturePresentation.notice {
        case .privateMode: "Private Mode is on — resume it above to start saving."
        case .denied: "Clipboard access is off — turn it on above to start."
        case .screenShare: "Capture is paused while sharing your screen."
        case .paused: "Capture is paused — resume it above to start saving."
        default: nil
        }
    }

    private var layout: PanelLayout { PanelLayout.resolved(panelLayoutRaw) }
    private var listDensity: PanelListDensity { PanelListDensity.resolved(panelListDensityRaw) }
    private var effectiveDensity: PanelListDensity { layout == .list ? listDensity : .standard }

    private func toggleListDensity() {
        if layout == .gallery {
            panelLayoutRaw = PanelLayout.list.rawValue
            panelListDensityRaw = PanelListDensity.compact.rawValue
        } else {
            panelListDensityRaw = listDensity.toggled.rawValue
        }
    }

    @ViewBuilder private func row(for item: ClipItem) -> some View {
        let index = search.visibleIndex(of: item.id)
        let shortcutNumber = index.flatMap { $0 < 9 ? $0 + 1 : nil }
        switch layout {
        case .list where search.isShowingContext:
            PanelContextRow(item: item, isAnchor: search.contextAnchorID == item.id) {
                listCard(for: item, shortcutNumber: shortcutNumber)
            }
        case .list:
            listCard(for: item, shortcutNumber: shortcutNumber)
        case .gallery:
            PanelGalleryCard(
                item: item, isSelected: search.isSelected(item.id),
                previewsHidden: model.previewsHidden,
                shortcutNumber: shortcutNumber, thumbnails: model.thumbnails,
                sensitiveLifetime: model.retentionPolicy.sensitiveLifetime)
        }
    }

    /// The list row: the clip as itself, its markers, and ⌘N for the first
    /// nine rows (Return on the selected one).
    private func listCard(for item: ClipItem, shortcutNumber: Int?) -> some View {
        ClipCard(
            item: item, isSelected: search.isSelected(item.id),
            previewsHidden: model.previewsHidden,
            shortcutNumber: shortcutNumber,
            thumbnail: model.thumbnails.cached(for: item),
            // Only the anchor claims the gliding highlight: two rows sharing one
            // matched id (a ⇧ range) would log and draw nothing.
            selectionNamespace: selectionNamespace,
            isSelectionAnchor: search.selectedItem?.id == item.id,
            sensitiveLifetime: model.retentionPolicy.sensitiveLifetime,
            // Context rows are picked by time, not by the query.
            match: search.isShowingContext ? nil : search.searchMode.match(for: search.query),
            density: listDensity,
            displayTimestamp: (search.isGroupedView && !item.isPinned)
                ? search.orderDate(of: item) : nil,
            showsDomainBadge: true)
    }

    @ViewBuilder
    private func quickOpenContextMenuItems(for item: ClipItem) -> some View {
        if ClipQuickOpenTarget.canOfferOpenURL(item: item, previewsHidden: model.previewsHidden) {
            Button("Open in browser") {
                model.openInBrowser(item, dismissesMainPanel: true)
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            .accessibilityIdentifier("row-open-url")
        }
        if ClipQuickOpenTarget.canOfferRevealInFinder(
            item: item, previewsHidden: model.previewsHidden)
        {
            Button("Reveal in Finder") {
                model.revealInFinder(item, dismissesMainPanel: true)
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .accessibilityIdentifier("row-reveal-in-finder")
        }
    }

    /// A row's context menu: quick-open, context, pin and board assignment, and the rest.
    @ViewBuilder
    private func contextMenu(for item: ClipItem) -> some View {
        quickOpenContextMenuItems(for: item)
        if !search.isShowingContext {
            Button("Show context") {
                if let index = search.visibleIndex(of: item.id) { select(index) }
                showContext()
            }
            .keyboardShortcut("j", modifiers: .command)
            .accessibilityIdentifier("row-show-context")
        }
        if model.canCopyImageText(item) {
            Button("Copy text from image") {
                // Land the result in the peek when this row can be selected;
                // otherwise fall back to the detached toast flow — never silence.
                if let index = search.filtered.firstIndex(where: { $0.id == item.id }) {
                    select(index)
                }
                let surface: AppModel.ManualOCRSurface =
                    search.selectedItem?.id == item.id ? .peek : .detached
                model.copyImageText(item, surface: surface)
            }
            .accessibilityIdentifier("image-copy-text")
        }
        Button(item.isPinned ? "Unpin" : "Pin") {
            model.togglePin(item)
        }
        Button("Save as snippet") {
            model.promoteToSnippet(item)
        }
        Button("Add to paste stack") {
            model.pushToStack(item)
        }
        Menu("Paste as") {
            ForEach(PasteTransform.allCases, id: \.self) { transform in
                Button(LocalizedStringKey(transform.title)) {
                    model.paste(item, transform: transform)
                }
            }
        }
        Menu("Add to board") {
            ForEach(model.boards) { board in
                Button {
                    model.assign(item, toBoard: board)
                } label: {
                    board.displayTitle
                }
            }
            Divider()
            Button("New board…") {
                boardNameField = ""
                boardSheet = .newForClip(item)
            }
            Button("Remove from board") { model.removeFromAllBoards(item) }
        }
        if item.isSensitive, item.kind != .image, model.secretRevealAllowed {
            Button("Not a secret") { model.beginNotSecretFlow(item) }
        } else if model.canMarkSecret(item) {
            Button("Mark as secret") { model.markSecret(item) }
        }
        Divider()
        Button("Delete", role: .destructive) {
            model.delete(item)
        }
    }

    /// The peek beside the list, for the row under the cursor.
    private func peekColumn(for selected: ClipItem) -> some View {
        let presentation = preview.presentation(for: selected)
        // The ZStack keeps the outgoing and incoming peek on top of
        // each other while they swap; laid out side by side they
        // would widen the pane for a frame.
        return ZStack {
            ClipPeek(
                item: selected,
                text: presentation.text,
                isTextEditable: presentation.isTextEditable,
                focus: $focus,
                isEditingInline: $peekIsEditingInline,
                actionPanelIsOpen: $peekActionPanelIsOpen,
                viewportHeight: $peekViewportHeight,
                transformRequest: transformRequest,
                revealRequest: revealRequest,
                isShort: peekIsShort,
                popOutRequest: popOutRequest,
                addToBoard: presentBoardPicker,
                addToLastBoard: { model.assignToLastBoard(search.selectedItems) },
                showContext: peekShowContext,
                onPopOut: { seed, currentText in
                    model.detachPeek(
                        item: selected,
                        text: currentText,
                        isTextEditable: presentation.isTextEditable,
                        seed: seed)
                },
                onEscape: { handleEscape() }
            )
            // Drafts, async save callbacks, and action state belong to
            // one clip only. A new selection gets a fresh preview identity.
            // Swapped instantly: keyboard navigation must not wait
            // on a cross-fade between two peeks.
            .id(selected.id)
        }
        .frame(minWidth: 320, idealWidth: 400, maxWidth: .infinity)
        .onGeometryChange(for: Bool.self) {
            $0.size.height < Self.shortPeekHeight
        } action: {
            peekIsShort = $0
        }
        // Only behind the peek: the list stays on the neutral surface.
        .background {
            ambientWash
                .animation(
                    GanchoMotion.smooth(reduceMotion: reduceMotion), value: ambientTint)
        }
    }

    private var stackIsShown: Bool { showsStack && !model.pasteStackEntries.isEmpty }

    /// Progressive Escape: clears one layer per press before hiding the panel.
    private func handleEscape() {
        // The sync question stays unanswered and comes back with the panel.
        if model.isSyncOptInPromptPresented {
            model.panel.hide()
            return
        }
        if showFilterPopover {
            closeFilterPopover()
            return
        }
        if peekActionPanelIsOpen {
            peekActionPanelIsOpen = false
            return
        }
        let action = search.nextEscapeAction(
            showShortcuts: showShortcuts, stackIsShown: stackIsShown)
        switch action {
        case .dismissShortcuts:
            dismissKeyboardShortcuts()
        case .closeStack:
            closeStack()
        case .exitContext:
            exitContext()
        case .clearInlineModeOrTokens, .clearQuery, .clearFilters, .hidePanel:
            applySearchEscape(action)
        }
    }

    private func applySearchEscape(_ action: PanelEscapeAction) {
        if railFocus != nil {
            railFocus = nil
            DispatchQueue.main.async { focus = .search }
            return
        }
        switch action {
        case .clearInlineModeOrTokens:
            search.clearInlineModeOrTokens()
            DispatchQueue.main.async { focus = .search }
        case .clearQuery:
            search.query = ""
            DispatchQueue.main.async { focus = .search }
        case .clearFilters:
            search.clearFilters()
            DispatchQueue.main.async { focus = .search }
        case .hidePanel:
            model.panel.hide()
        case .dismissShortcuts, .closeStack, .exitContext:
            break
        }
    }

    /// The footer's toggle. Opening hands the keyboard back to the search
    /// field; an inline edit in the peek is never swapped out from under it.
    private var stackBinding: Binding<Bool> {
        Binding(
            get: { stackIsShown },
            set: { open in
                guard !peekIsEditingInline else { return }
                showsStack = open
                if open {
                    cancelPendingPaste()
                    railFocus = nil
                    focus = .search
                }
            })
    }

    /// esc and the dock's last button: end an active run, then leave the stack.
    private func closeStack() {
        if model.pasteStack.isRunActive { model.endStackRun() }
        showsStack = false
    }

    /// The peek offers Show context outside context mode only.
    private var peekShowContext: (() -> Void)? {
        search.isShowingContext ? nil : { showContext() }
    }

    private func showContext() {
        cancelPendingPaste()
        railFocus = nil
        showFilterPopover = false
        Task { await search.enterContext() }
    }

    private func exitContext() {
        cancelPendingPaste()
        railFocus = nil
        search.exitContext()
        Task { await search.refresh() }
    }

    private func openKeyboardShortcutsIfAllowed() {
        guard !peekIsEditingInline, !showBoardPicker, !model.isSyncOptInPromptPresented,
            presentedSheet == nil, boardSheet == nil, boardPendingDeletion == nil,
            !showShortcuts
        else { return }
        cancelPendingPaste()
        showShortcuts = true
    }

    private func toggleKeyboardShortcuts() {
        if showShortcuts {
            dismissKeyboardShortcuts()
        } else {
            cancelPendingPaste()
            showShortcuts = true
        }
    }

    private func dismissKeyboardShortcuts() {
        showShortcuts = false
        restoreFocusToSearch()
    }

    private func restoreFocusToSearch() {
        DispatchQueue.main.async { focus = .search }
    }

    /// Abandon both the captured key action and the read resolving it.
    private func cancelPendingPaste() {
        search.cancelPendingPaste()
        pasteTask?.cancel()
    }

    private var visibleUpNext: UpNextSlot? {
        guard let slot = model.upNextSlot, !model.pendingDeletionIDs.contains(slot.item.id)
        else { return nil }
        let firstRow =
            search.isGroupedView ? search.groups.first?.rows.first : search.filtered.first
        guard !search.isShowingContext else { return nil }
        let visibility = UpNextVisibility(
            isEnabled: model.intelligence.upNext, previewsHidden: model.previewsHidden,
            isBrowsing: ClipListShape.isBlank(search.query) && !search.hasActiveFilter,
            firstRowID: firstRow?.id)
        return visibility.shows(slot.item.id) ? slot : nil
    }

    private func pasteSelected(
        plain: Bool, includingSnippet: Bool = false, expectedSnippet: ClipContentVersion? = nil
    ) {
        guard !showShortcuts else { return }
        let key = PanelSearchModel.PasteRequestKey(
            interaction: search.pasteInteractionID, plain: plain,
            includingSnippet: includingSnippet)
        guard pendingPaste?.key != key else { return }
        pasteTask?.cancel()
        let request = search.beginPasteRequest()
        pendingPaste = (request, key)
        pasteTask = Task {
            defer {
                if pendingPaste?.request == request {
                    pendingPaste = nil
                    pasteTask = nil
                }
            }
            let target = await search.resolvePasteTarget(
                includingSnippet: includingSnippet, requestID: request)
            guard let target, !Task.isCancelled
            else { return }
            if let expectedSnippet {
                guard target.isSnippet, ClipContentVersion(target.item) == expectedSnippet else {
                    model.reportSnippetUnavailable()
                    return
                }
            }
            if target.isSnippet {
                await invokeSnippet(target.item, interaction: key.interaction)
            } else {
                model.paste(target.item, asPlainText: plain)
            }
        }
    }

    /// Resolves a clicked row against the current list; a row that already
    /// left it (mid-refresh) is ignored.
    private func select(_ item: ClipItem, toggling: Bool) {
        guard let index = search.visibleIndex(of: item.id) else { return }
        select(index, toggling: toggling)
    }

    /// Select a row without acting on it (the click + arrow path). Re-grabs
    /// search focus so type-to-search and Enter-to-paste keep working after a
    /// click lands focus on the row.
    private func select(_ index: Int, toggling: Bool = false) {
        search.select(index, toggling: toggling)
        railFocus = nil
        focus = .search
    }

    private func extendSelection(by delta: Int) -> KeyPress.Result {
        // ⇧↑↓ grow the range by a row of cards in the gallery, like plain ↑↓.
        let step = layout == .gallery ? galleryColumns : 1
        search.moveSelection(by: delta * step, extending: true)
        if delta > 0 { Task { await search.loadMoreIfNeeded(search.selectedIndex) } }
        focus = .search
        return .handled
    }

    // MARK: - Rail keyboard navigation (filters + boards above the list)

    /// Which way ⌘↑/⌘↓ walk the recall list (newest first: older = deeper).
    private enum RecallStep { case older, newer }

    /// Shell-style recall of remembered searches. First ⌘↑ loads the
    /// list and applies the newest; further ⌘↑ walk older; ⌘↓ walks back and,
    /// past the newest, clears the field and ends the session. Plain ↑↓ are
    /// untouched — they navigate the list.
    private func recallSearch(_ step: RecallStep) -> KeyPress.Result {
        if searchHistory.isEmpty {
            guard step == .older else { return .handled }
            Task { @MainActor in
                searchHistory = await model.recentSearches()
                applyRecall(at: 0)
            }
            return .handled
        }
        switch step {
        case .older: applyRecall(at: (historyCursor ?? -1) + 1)
        case .newer: applyRecall(at: (historyCursor ?? 0) - 1)
        }
        return .handled
    }

    private func applyRecall(at index: Int) {
        guard !searchHistory.isEmpty else { return }
        guard index >= 0 else {
            // Walked past the newest entry: back to an empty field.
            historyCursor = nil
            recalledQuery = ""
            search.query = ""
            return
        }
        let clamped = min(index, searchHistory.count - 1)
        historyCursor = clamped
        recalledQuery = searchHistory[clamped]
        search.query = searchHistory[clamped]
    }

    /// Resolve an arrow / Space / Enter keypress through the pure
    /// `PanelNavigation` reducer, then apply the next state back onto the search
    /// model + view and run the two effects the reducer can't be pure about:
    /// moving SwiftUI focus into the peek, and pulling the next page. Returns
    /// `.ignored` only when the reducer did not consume the key.
    private func handleNav(_ key: PanelNavigationKey) -> KeyPress.Result {
        if blocksListKeys { return .handled }
        let context = PanelNavigationContext(
            rowCount: search.filtered.count,
            boardIDs: model.boards.map(\.id),
            hasSelection: search.selectedItem != nil,
            columns: layout == .gallery ? galleryColumns : 1,
            hasRail: !search.isShowingContext)
        let state = PanelNavigationState(
            railFocus: railFocus,
            selectedIndex: search.selectedIndex,
            kindFilter: search.kindFilter,
            selectedBoardID: search.selectedBoardID)
        let result = PanelNavigation.reduce(key, state: state, context: context)
        // Write back only what changed — avoids spurious `@State`/`@Observable`
        // invalidations (and a no-op `onChange`) on a plain arrow keypress.
        if railFocus != result.state.railFocus {
            search.cancelPendingPaste()
            railFocus = result.state.railFocus
        }
        if search.selectedIndex != result.state.selectedIndex {
            search.moveCursor(to: result.state.selectedIndex)
        }
        if search.kindFilter != result.state.kindFilter {
            search.kindFilter = result.state.kindFilter
        }
        if search.selectedBoardID != result.state.selectedBoardID {
            search.selectedBoardID = result.state.selectedBoardID
        }
        if result.openNewBoard {
            railFocus = nil
            boardNameField = ""
            boardSheet = .new
        } else if result.openFilters {
            openFilterPopover()
        }
        if result.focusPeek, !stackIsShown { focus = .peek }
        if let index = result.loadMoreAt { Task { await search.loadMoreIfNeeded(index) } }
        return result.handled ? .handled : .ignored
    }

    /// ⌘[ and ⌘]. From the list the ring stays put, so nothing else speaks the board.
    private func cycleBoard(_ key: PanelNavigationKey) {
        let (board, rail) = (search.selectedBoardID, railFocus)
        _ = handleNav(key)
        guard search.selectedBoardID != board, railFocus == rail else { return }
        let index = model.boards.firstIndex { $0.id == search.selectedBoardID }
        announceRail(.boards(index.map { $0 + 1 } ?? 0))
    }

    /// The keyword-match banner above the list: ⏎ inserts the snippet (a
    /// template opens the fill sheet first).
    private func snippetBanner(_ snippet: ClipItem) -> some View {
        Button {
            pasteSelected(
                plain: false, includingSnippet: true, expectedSnippet: ClipContentVersion(snippet))
        } label: {
            HStack(spacing: GanchoTokens.Spacing.xs) {
                Image(systemName: "bolt.fill").panelFont(.caption)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Insert snippet").panelFont(.caption2).foregroundStyle(.secondary)
                    Text(snippet.title.isEmpty ? snippet.preview : snippet.title)
                        .panelFont(.callout, .semibold).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "return").panelFont(.caption2).foregroundStyle(.secondary)
            }
            .padding(.horizontal, GanchoTokens.Spacing.sm)
            .padding(.vertical, GanchoTokens.Spacing.xs)
            .background(
                GanchoTokens.Palette.controlFill,
                in: RoundedRectangle(cornerRadius: GanchoTokens.Radius.md, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, GanchoTokens.Spacing.xxs)
        .accessibilityIdentifier("snippet-insert-banner")
    }

    /// Invoke a snippet: fill its {fields} via a sheet if it's a template,
    /// otherwise paste straight away (incrementing its usage count).
    private func invokeSnippet(_ snippet: ClipItem, interaction: UUID) async {
        guard let body = await model.snippetBody(for: snippet),
            !Task.isCancelled, search.pasteInteractionID == interaction
        else { return }
        if !snippet.isLiteralText, SnippetTemplate.needsFilling(body) {
            presentedSheet = .snippet(SnippetFillRequest(snippet: snippet, body: body))
        } else {
            model.pasteSnippet(snippet, values: [:])
        }
    }
}
