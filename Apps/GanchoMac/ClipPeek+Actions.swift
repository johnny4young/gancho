import AppKit
import GanchoAI
import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

// MARK: - Keyboard actions

extension ClipPeek {
    /// The keyboard order: the dock's visible verbs, then a secret's actions.
    /// Everything else lives behind ⌘K.
    var navActions: [PeekAction] { shownDockActions + secretActions }

    /// The transforms apply to a clip the peek is showing in full; both
    /// checks already rule out a masked one.
    var offersTransforms: Bool {
        (canTransform || canSmartPaste) && !model.preferences.isPrivateModePaused
    }

    /// Paste variants first (the common case), then OCR, Pin, Board and Stack.
    var dockActions: [PeekAction] {
        var actions: [PeekAction] = [
            PeekAction(
                id: "preview-paste", title: pasteTitle,
                symbol: model.pasteTarget.label == .copy ? "doc.on.doc" : "doc.on.clipboard",
                shortTitle: pasteShortTitle, leadingIcon: pasteTargetIcon, shortcut: "↩"
            ) {
                model.paste(item)
            },
            PeekAction(
                id: "preview-paste-plain", title: "Paste plain", symbol: "doc.plaintext",
                shortTitle: "Plain", shortcut: "⌥↩"
            ) {
                model.paste(item, asPlainText: true)
            }
        ]
        if isDetached, model.pasteTarget.label != .copy {
            actions.append(
                PeekAction(id: "preview-copy", title: "Copy", symbol: "doc.on.doc") {
                    model.copyClip(item)
                })
        }
        if let convertAction { actions.append(convertAction) }
        // APPENDED, never inserted at 0: `actionIndex` resets to 0 whenever peek
        // takes focus and Return runs `navActions[actionIndex]`, so position 0 IS
        // the default keyboard action. Putting OCR there would silently turn
        // Return on an image clip from Paste into Copy text from image.
        if model.canCopyImageText(item) {
            actions.append(
                PeekAction(
                    id: "image-copy-text", title: "Copy text from image", symbol: "text.viewfinder",
                    shortTitle: "Copy text", shortcut: "⇧⌘C"
                ) { model.copyImageText(item, surface: .peek) })
        }
        actions.append(
            PeekAction(
                id: "preview-pin", title: item.isPinned ? "Unpin" : "Pin",
                symbol: item.isPinned ? "pin.slash" : "pin", shortcut: "⌘P"
            ) { model.togglePin(item) })
        actions.append(
            PeekAction(
                id: "preview-board", title: "Add to board", symbol: "tray", shortTitle: "Board",
                shortcut: "⌘B"
            ) { addToBoard() })
        actions.append(
            PeekAction(
                id: "preview-stack", title: "Add to paste stack", symbol: "square.stack.3d.up",
                shortTitle: "Stack", shortcut: "⌥⌘↩"
            ) { model.pushToStack(item) })
        if let showContext {
            actions.append(
                PeekAction(
                    id: "preview-context", title: "Show context", symbol: "clock",
                    shortTitle: "Context", shortcut: "⌘J"
                ) { showContext() })
        }
        return actions
    }

    private var pasteTitle: LocalizedStringKey {
        switch model.pasteTarget.label {
        case .pasteInto(let app): "Paste into \(app)"
        case .paste: "Paste"
        case .copy: "Copy"
        }
    }

    /// "Paste" once the dock has no room to name the app, or beside its icon.
    private var pasteShortTitle: LocalizedStringKey? {
        if case .pasteInto = model.pasteTarget.label { return "Paste" }
        return nil
    }

    private var pasteTargetIcon: NSImage? {
        guard case .pasteInto = model.pasteTarget.label,
            let bundleID = model.pasteTarget.bundleID
        else { return nil }
        return SourceApp.icon(forBundleID: bundleID)
    }

    /// A colour clip's Convert, a dock action with ⇧↩; its formats open in the result box.
    var convertAction: PeekAction? {
        guard colorValue != nil, !hidesPreview else { return nil }
        return PeekAction(
            id: "preview-convert", title: "Convert", symbol: "arrow.triangle.2.circlepath",
            shortcut: "⇧↩"
        ) {
            smartPasteFailed = false
            translationFailed = false
            actionResult = try? DevActions.run(.convertColor, on: presentedText)
        }
    }

    var canPickColor: Bool {
        item.kind == .image && !hidesPreview && model.thumbnails.cached(for: item) != nil
    }
}

// MARK: - Action dock and board suggestion

extension ClipPeek {
    /// The action dock, one row: Return's verb is the only filled control, the
    /// others are quiet text with their keys, and Actions closes the row. The
    /// widest tier that fits wins; Actions lists every verb either way.
    var dock: some View {
        let actions = dockActions
        let tiers = PeekDockFold.tiers(
            for: actions.map(\.id),
            primaryHasShortTitle: actions.first?.shortTitle != nil
                && actions.first?.leadingIcon == nil)
        // A slot of the row's own height: in the overlay the tiers are measured
        // once, at the final width, not for every width the peek's stacks probe.
        return Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: PeekActionButton.dockHeight * typeScale)
            .overlay {
                ViewThatFits(in: .horizontal) {
                    ForEach(tiers, id: \.self) { tier in
                        dockRow(actions, tier: tier)
                    }
                }
            }
            .onPreferenceChange(DockVisibleIDs.self) { [shown = $visibleDockIDs] ids in
                shown.wrappedValue = ids
            }
            .sheet(item: $recipeRequest) { request in
                TextRecipeReview(clipID: request.clipID, followsPanel: !isDetached)
                    .environment(model)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("peek-dock")
    }

    private func dockRow(_ actions: [PeekAction], tier: PeekDockFold.Tier) -> some View {
        let visible = tier.visible
        let shown = actions.filter { visible.contains($0.id) }
        return HStack(spacing: GanchoTokens.Spacing.xxs) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, action in
                actionButton(
                    action, index: index,
                    style: .dock(isPrimary: index == 0, short: tier.shortPrimary))
            }
            Spacer(minLength: 0)
            actionsButton
        }
        .preference(key: DockVisibleIDs.self, value: visible)
    }

    /// The dock verbs in the row right now: the keyboard moves among these.
    var shownDockActions: [PeekAction] {
        let actions = dockActions
        let shown = actions.filter { visibleDockIDs.contains($0.id) }
        return shown.isEmpty ? actions : shown
    }

    /// Arrowing through rows must not compute an embedding per row.
    func loadSuggestedBoard() async {
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else { return }
        suggestedBoard = await model.suggestedBoard(for: item)
    }

    func actionButton(
        _ action: PeekAction, index: Int, style: PeekActionButton.Style
    ) -> some View {
        PeekActionButton(
            action: action, style: style,
            isFocused: focus.wrappedValue == .peek && index == actionIndex
        ) {
            actionIndex = index
            action.run()
        }
    }

    /// The board suggestion, the hero card's last row. Accepting files the
    /// clip; the ✕ dismisses it. Auto-board never files silently.
    func suggestionRow(_ board: Pinboard) -> some View {
        let name = Text(verbatim: board.name).fontWeight(.semibold)
            .foregroundStyle(GanchoTokens.Palette.ink)
        return HStack(spacing: GanchoTokens.Spacing.xs) {
            Image(systemName: "tray")
            Text("Looks like your \(name) board").lineLimit(1)
            Spacer(minLength: 0)
            Button("Add") {
                model.assign(item, toBoard: board)
                suggestedBoard = nil
            }
            .ganchoTextButton()
            Button {
                suggestedBoard = nil
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless).foregroundStyle(GanchoTokens.Palette.ink3)
            .help(Text("Dismiss"))
            .accessibilityLabel(Text("Dismiss"))
        }
        .panelFont(.subheadline)
        .foregroundStyle(GanchoTokens.Palette.ink2)
        .padding(.horizontal, GanchoTokens.Spacing.sm)
        .frame(minHeight: 36)
        .background(
            GanchoTokens.Palette.controlFill,
            in: UnevenRoundedRectangle(
                bottomLeadingRadius: GanchoTokens.Radius.lg,
                bottomTrailingRadius: GanchoTokens.Radius.lg, style: .continuous)
        )
        .overlay(alignment: .top) {
            Rectangle().fill(GanchoTokens.Palette.hairline)
                .frame(height: GanchoTokens.Stroke.hairline)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("board-suggestion")
    }
}

/// The ids of the dock tier on screen, reported by the row that fits.
private struct DockVisibleIDs: PreferenceKey {
    static let defaultValue: [String] = []

    static func reduce(value: inout [String], nextValue: () -> [String]) {
        value += nextValue()
    }
}
