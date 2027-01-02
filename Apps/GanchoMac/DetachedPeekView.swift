import AppKit
import ClipboardCore
import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// Persistent floating host for a detached `ClipPeek` and its active transform
/// session. Independent from the ephemeral quick panel's visibility and search state.
struct DetachedPeekView: View {
    let clipID: UUID
    let coordinator: DetachedPeekCoordinator
    let onClose: () -> Void
    let onTogglePinnedOnTop: () -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage private var panelTextSizeRaw: String
    @AppStorage private var panelContentFontRaw: String

    @State private var item: ClipItem
    @State private var text: String
    @State private var isTextEditable: Bool
    @State private var isAvailable = true
    @FocusState private var focus: PanelFocus?
    @State private var isEditingInline = false
    @State private var actionPanelIsOpen = false
    @State private var isShort = false
    @State private var peekViewportHeight: CGFloat = 340
    @State private var transformRequest = 0
    @State private var revealRequest = 0
    @State private var showBoardPicker = false
    @State private var refreshGeneration: UInt64 = 0
    @State private var undoRestoreToken = 0

    nonisolated private static let shortPeekHeight: CGFloat = 500

    init(
        initialItem: ClipItem,
        initialText: String,
        initialIsTextEditable: Bool,
        coordinator: DetachedPeekCoordinator,
        onClose: @escaping () -> Void,
        onTogglePinnedOnTop: @escaping () -> Void,
        displayDefaults: UserDefaults
    ) {
        self.clipID = initialItem.id
        // The panel's store, so isolated and UI-test launches read their own suite.
        _panelTextSizeRaw = AppStorage(
            wrappedValue: PanelTextSize.standard.rawValue, PanelTextSize.storageKey,
            store: displayDefaults)
        _panelContentFontRaw = AppStorage(
            wrappedValue: PanelContentFont.geist.rawValue, PanelContentFont.storageKey,
            store: displayDefaults)
        self.coordinator = coordinator
        self.onClose = onClose
        self.onTogglePinnedOnTop = onTogglePinnedOnTop
        _item = State(initialValue: initialItem)
        _text = State(initialValue: initialText)
        _isTextEditable = State(initialValue: initialIsTextEditable)
    }

    private var windowState: DetachedPeekWindowState? {
        coordinator.window(for: clipID)
    }

    private var isPinnedOnTop: Bool {
        windowState?.isPinnedOnTop ?? coordinator.defaultPinnedOnTop
    }

    private var isDeletedPendingUndo: Bool {
        model.pendingDeletionIDs.contains(clipID)
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            content
        }
        .environment(\.panelTypeScale, PanelTextSize.resolved(panelTextSizeRaw).scale)
        .environment(\.panelContentFont, PanelContentFont.resolved(panelContentFontRaw))
        .environment(\.ganchoOpaqueSurfaces, true)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(GanchoTokens.Palette.surface(.panel))
        .background { commandShortcutButtons }
        .overlay { boardPickerOverlay }
        .onAppear {
            model.refreshPasteTarget()
        }
        .onReceive(
            NSWorkspace.shared.notificationCenter.publisher(
                for: NSWorkspace.didActivateApplicationNotification)
        ) { _ in
            model.refreshPasteTarget()
        }
        .onChange(of: model.previewsHidden) { _, hidden in
            if hidden { showBoardPicker = false }
        }
        .onChange(of: isEditingInline || actionPanelIsOpen || showBoardPicker, initial: true) {
            _, blocked in
            model.detachedPeekWindows.setEscapeCloseAllowed(!blocked, for: clipID)
        }
        .onChange(of: model.pendingDeletionIDs) { oldPending, newPending in
            let wasPending = oldPending.contains(clipID)
            let isPending = newPending.contains(clipID)
            guard wasPending != isPending else { return }
            if isPending {
                showBoardPicker = false
                isEditingInline = false
                actionPanelIsOpen = false
            } else {
                // Keep content hidden until store re-verification confirms restore vs purge.
                isAvailable = false
                undoRestoreToken &+= 1
            }
        }
        // Retention purges on a five-minute tick; a persistent window closes on time.
        .task(id: item.expiresAt) {
            guard let expiresAt = item.expiresAt else { return }
            try? await Task.sleep(for: .seconds(max(0, expiresAt.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            onClose()
        }
        .task(id: undoRestoreToken) {
            guard undoRestoreToken > 0 else { return }
            await refreshFromStore(forceContent: true)
        }
        .task {
            let changes = model.storeChanges.subscribe()
            await Task.yield()
            focus = .peek
            await refreshFromStore(forceContent: true)
            for await _ in StoreChangeCoalescer().batches(of: changes) {
                await refreshFromStore(forceContent: false)
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: GanchoTokens.Spacing.xs) {
            Spacer(minLength: 0)
            pinOnTopButton
        }
        .padding(.leading, 40)
        .padding(.trailing, GanchoTokens.Spacing.sm)
        .frame(height: 36)
        .background { WindowDragArea() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("detached-peek-topbar")
    }

    private var pinOnTopButton: some View {
        let isPinned = isPinnedOnTop
        return Button(action: onTogglePinnedOnTop) {
            HStack(spacing: 5) {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                Text("Always on top")
            }
            .panelFont(.caption, isPinned ? .semibold : .medium)
            .padding(.horizontal, GanchoTokens.Spacing.xs)
            .frame(height: 22)
            .ganchoTab(selected: isPinned, idle: GanchoTokens.Palette.ink2, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(
                        GanchoTokens.Palette.hairline, lineWidth: GanchoTokens.Stroke.hairline
                    )
                    .allowsHitTesting(false)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(
            isPinned
                ? Text("Unpin floating window")
                : Text("Keep window on top of other apps")
        )
        .accessibilityLabel(Text("Always on top"))
        .accessibilityValue(isPinned ? Text("On") : Text("Off"))
        .accessibilityAddTraits(isPinned ? .isSelected : [])
        .accessibilityIdentifier("detached-peek-pin-toggle")
    }

    @ViewBuilder private var content: some View {
        if isDeletedPendingUndo {
            unavailableState(
                title: "Clip deleted",
                systemImage: "trash",
                identifier: "detached-peek-deleted")
        } else if !isAvailable {
            unavailableState(
                title: "Preview unavailable",
                systemImage: "tray",
                identifier: "detached-peek-unavailable")
        } else {
            ClipPeek(
                item: item,
                text: text,
                isTextEditable: isTextEditable,
                focus: $focus,
                isEditingInline: $isEditingInline,
                actionPanelIsOpen: $actionPanelIsOpen,
                viewportHeight: $peekViewportHeight,
                transformRequest: transformRequest,
                revealRequest: revealRequest,
                isShort: isShort,
                isDetached: true,
                externalSeed: windowState?.seed ?? DetachedPeekTransformSeed(),
                externalSeedRevision: windowState?.seedRevision ?? 0,
                addToBoard: presentBoardPicker,
                addToLastBoard: { model.assignToLastBoard([item]) },
                showContext: nil,
                onPopOut: nil,
                onCloseDetached: onClose
            )
            .id(item.id)
            // The peek holds the seed now; a rebuild after delete-and-undo starts clean.
            .onChange(of: windowState?.seedRevision, initial: true) { _, _ in
                coordinator.consumeSeed(for: clipID)
            }
            .onGeometryChange(for: Bool.self) {
                $0.size.height < Self.shortPeekHeight
            } action: {
                isShort = $0
            }
        }
    }

    private func unavailableState(
        title: LocalizedStringKey, systemImage: String, identifier: String
    ) -> some View {
        VStack(spacing: GanchoTokens.Spacing.md) {
            ContentUnavailableView(title, systemImage: systemImage)
            Button("Close", action: onClose)
                .ganchoButtonStyle(.secondary)
                .accessibilityIdentifier("detached-peek-close")
        }
        .padding(GanchoTokens.Spacing.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder private var boardPickerOverlay: some View {
        if showBoardPicker {
            PanelBoardPicker(items: [item]) {
                showBoardPicker = false
                focus = .peek
            }
            .animation(GanchoMotion.smooth(reduceMotion: reduceMotion), value: showBoardPicker)
        }
    }

    private var commandsDisabled: Bool {
        isEditingInline || showBoardPicker || !isAvailable || isDeletedPendingUndo
            || model.previewsHidden
    }

    private var commandShortcutButtons: some View {
        Group {
            Button("") { model.detachedPeekWindows.closeFromKeyboard(clipID: clipID) }
                .keyboardShortcut("w", modifiers: .command)
            Button("") { GanchoMenuBarCommand.settings.perform(on: model) }
                .keyboardShortcut(",", modifiers: .command)
                .disabled(isEditingInline || showBoardPicker)
            ToastUndoShortcut()
            // esc closes Actions even when nothing in the window has the keyboard.
            Button("") { actionPanelIsOpen = false }
                .keyboardShortcut(.cancelAction)
                .disabled(!actionPanelIsOpen)
            Group {
                Button("") { transformRequest += 1 }
                    .keyboardShortcut("k", modifiers: .command)
                Button("") { transformRequest += 1 }
                    .keyboardShortcut("t", modifiers: .command)
                Button("") { model.paste(item) }
                    .keyboardShortcut("v", modifiers: .command)
                Button("") { model.paste(item, asPlainText: true) }
                    .keyboardShortcut("v", modifiers: [.command, .option])
                Button("") { model.togglePin(item) }
                    .keyboardShortcut("p", modifiers: .command)
                Button("") { presentBoardPicker() }
                    .keyboardShortcut("b", modifiers: .command)
                Button("") { model.assignToLastBoard([item]) }
                    .keyboardShortcut("b", modifiers: [.command, .shift])
                Button("") { model.copyImageText(item, surface: .peek) }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                Button("") {
                    if ClipQuickOpenTarget.canOfferOpenURL(
                        item: item, previewsHidden: model.previewsHidden)
                    {
                        model.openInBrowser(item, dismissesMainPanel: false)
                    }
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                Button("") {
                    if ClipQuickOpenTarget.canOfferRevealInFinder(
                        item: item, previewsHidden: model.previewsHidden)
                    {
                        model.revealInFinder(item, dismissesMainPanel: false)
                    }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            }
            .disabled(commandsDisabled)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    private func presentBoardPicker() {
        guard !model.previewsHidden, isAvailable, !isDeletedPendingUndo else { return }
        showBoardPicker = true
    }

    private func refreshFromStore(forceContent: Bool) async {
        refreshGeneration &+= 1
        let generation = refreshGeneration
        let store = model.store
        let loaded: ClipItem??
        do { loaded = try await model.visibleItem(id: clipID) } catch { loaded = nil }
        guard !Task.isCancelled, generation == refreshGeneration else { return }
        guard let found = loaded else { return dropContent(closing: false) }
        guard let fresh = found else {
            // Gone for good (undo window over, sync delete, retention): close the window.
            if !model.pendingDeletionIDs.contains(clipID) { dropContent(closing: true) }
            return
        }
        if ClipSafePresentation.requiresMasking(fresh)
            || fresh.expiresAt.map({ $0 <= .now }) == true
        {
            return dropContent(closing: true)
        }

        let versionChanged = ClipContentVersion(fresh) != ClipContentVersion(item)
        item = fresh
        isAvailable = true
        guard forceContent || versionChanged else { return }
        guard fresh.kind != .image, fresh.kind != .fileReference else {
            isTextEditable = false
            return
        }

        let payload = await ClipPreviewLoader().load(fresh) { id in
            try await store.content(for: id)
        }
        guard !Task.isCancelled, generation == refreshGeneration else { return }
        apply(payload, of: fresh)
    }

    private func apply(_ payload: ClipPreviewPayload, of fresh: ClipItem) {
        switch payload {
        case .text(let loadedText):
            if text != loadedText { text = loadedText }
            isTextEditable =
                !ClipSafePresentation.requiresMasking(fresh) && fresh.kind.allowsTextEditing
        case .masked:
            dropContent(closing: true)
        case .binary, .fileReferences:
            isTextEditable = false
        case .unavailable:
            dropContent(closing: false)
        }
    }

    private func dropContent(closing: Bool) {
        text = ""
        isTextEditable = false
        showBoardPicker = false
        isEditingInline = false
        actionPanelIsOpen = false
        if closing { onClose() } else { isAvailable = false }
    }
}
