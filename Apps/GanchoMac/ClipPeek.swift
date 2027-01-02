import AppKit
import ClipboardCore
import Combine
import GanchoAI
import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// ClipPeek — a Quick-Look-style rich preview (the design's component): a
/// kind-aware hero, an insight strip (source app · time · expiry · boards),
/// the kind's offline transforms, and an action dock (Paste / Paste plain /
/// Pin / Board) with the Dev Actions as chips above it. Sensitive clips stay
/// masked here; revealing them takes an explicit transform.
struct ClipPeek: View {
    let item: ClipItem
    let text: String
    let isTextEditable: Bool
    /// ⌘B: the board picker belongs to the panel, which files the whole
    /// selection; the dock's Board action just asks for it.
    let addToBoard: () -> Void
    /// ⇧⌘B: file the selection into the last board, as from the list.
    let addToLastBoard: () -> Void
    /// Lists the clips copied around this one; nil while that list shows.
    let showContext: (() -> Void)?
    /// Tells the panel an inline editor owns the keyboard, so a window regaining
    /// key status does not pull focus back to the search field.
    @Binding var isEditingInline: Bool
    /// The action panel is open, so the status footer shows its keys.
    @Binding var actionPanelIsOpen: Bool
    /// Inner viewport height owned outside `.id(...)` so selection switches
    /// keep image hero sizing steady from the first frame.
    @Binding var viewportHeight: CGFloat
    /// Bumped by the panel's ⌘K.
    let transformRequest: Int
    /// The peek column is shorter than `PanelView.shortPeekHeight` (the Compact
    /// and Standard presets): the link hero tightens so its paste rows and
    /// board suggestion sit above the dock without scrolling.
    let isShort: Bool
    /// Bumped by the panel's ⌘R.
    let revealRequest: Int
    /// Shared with the list: the peek owns the keyboard when this equals `.peek`
    /// (entered with → from the list, left with ←).
    var focus: FocusState<PanelFocus?>.Binding
    let isDetached: Bool
    let popOutRequest: Int
    let externalSeed: DetachedPeekTransformSeed
    let externalSeedRevision: UInt64
    let onPopOut: ((DetachedPeekTransformSeed, String) -> Void)?
    let onCloseDetached: (() -> Void)?
    let onEscape: (() -> Void)?
    @Environment(AppModel.self) var model
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.locale) var locale
    @State var recipeRequest: TextRecipeReviewRequest?
    @State var actionResult: String?
    @State var secretGateContent: DetachedPeekContent?
    @State var showsActionPanel = false
    /// The Actions row for the shortcuts card waits for the panel to stop owning the keyboard.
    @State var opensShortcutsWhenPanelCloses = false
    /// Where the keyboard goes back to when the action panel closes.
    @State var actionPanelReturnFocus: PanelFocus = .search
    /// A fresh identity for each opening of the action panel.
    @State var actionPanelOpenCount = 0
    /// The opening whose filter has had its turn at the keyboard.
    @State var settledActionPanel = 0
    /// The dock verbs the row has room for; empty until the dock reports.
    @State var visibleDockIDs: [String] = []
    @Environment(\.panelTypeScale) var typeScale
    @State var transformPipeline = TransformPipeline()
    @State var chainMemo = TransformChainMemo()
    @State var describeMode = false
    @State var describedChange: DescribedChange?
    @State var describeRequest = UUID()
    /// A transform's own text field (a change request, a recipe name) has the keyboard.
    @State var isEditingTransformField = false
    @State private var boardIDs: Set<UUID> = []
    @State private var syncState: ClipUploadState?
    /// Smart Paste can run the on-device model — show a spinner while it thinks.
    @State var translationTargets: [TranslationDestination] = []
    @State var translationFailed = false
    /// A failed Smart Paste shows a note; it is never a result to paste.
    @State var smartPasteFailed = false
    @State var translationRefresh = 0
    @State var translationTask: Task<Void, Never>?
    @State var translationRequestID = UUID()
    @State var isThinking = false
    /// The board auto-board thinks this clip belongs to (a suggestion, never
    /// auto-filed); nil until computed or once accepted/dismissed.
    @State var suggestedBoard: Pinboard?
    /// The highlighted action while the peek owns the keyboard (focus == .peek).
    @State var actionIndex = 0
    /// User-authored titles are edited inline; drafts never mutate the store
    /// until Save succeeds.
    @State private var presentedTitle: String
    @State private var titleDraft: String
    @State private var isEditingTitle = false
    @State private var isSavingTitle = false
    @State private var titleSaveFailed = false
    @FocusState private var isTitleFieldFocused: Bool
    /// The current durable body. The text editor changes this only after Save;
    /// transforms and Smart Paste therefore use the just-saved value.
    @State var presentedText: String
    /// Starts true so Pop out stays hidden until the off-main secret scan clears it.
    @State var revealsSecret = true
    /// While the multiline editor owns the keyboard, parent navigation must
    /// not intercept Return, arrows, or Escape.
    @State private var isEditingText = false
    @State private var isRewritingParts = false
    /// Shared by the two OCR views (regions over the thumbnail, section under
    /// it): the line under the cursor, the line just copied, the reveal state
    /// of a recognized secret, and whether the inline editor has the keyboard.
    @State private var ocrHoveredLine: Int?
    @State private var ocrCopiedLine: Int?
    @State var ocrRevealSecret = false
    @State private var isEditingOCR = false
    @State private var isPickingColor = false
    @State var secretReveal = SecretReveal()
    @State var secretText: String?
    /// Bumped by every hide, so a reveal read that finishes after one never shows.
    @State var secretHideCount = 0

    init(
        item: ClipItem, text: String, isTextEditable: Bool,
        focus: FocusState<PanelFocus?>.Binding, isEditingInline: Binding<Bool>,
        actionPanelIsOpen: Binding<Bool>,
        viewportHeight: Binding<CGFloat> = .constant(340),
        transformRequest: Int = 0, revealRequest: Int = 0, isShort: Bool = false,
        isDetached: Bool = false, popOutRequest: Int = 0,
        externalSeed: DetachedPeekTransformSeed = DetachedPeekTransformSeed(),
        externalSeedRevision: UInt64 = 0,
        addToBoard: @escaping () -> Void, addToLastBoard: @escaping () -> Void,
        showContext: (() -> Void)? = nil,
        onPopOut: ((DetachedPeekTransformSeed, String) -> Void)? = nil,
        onCloseDetached: (() -> Void)? = nil,
        onEscape: (() -> Void)? = nil
    ) {
        self.item = item
        self.text = text
        self.isTextEditable = isTextEditable
        self.focus = focus
        _isEditingInline = isEditingInline
        _actionPanelIsOpen = actionPanelIsOpen
        _viewportHeight = viewportHeight
        self.transformRequest = transformRequest
        self.revealRequest = revealRequest
        self.isShort = isShort
        self.isDetached = isDetached
        self.popOutRequest = popOutRequest
        self.externalSeed = externalSeed
        self.externalSeedRevision = externalSeedRevision
        self.addToBoard = addToBoard
        self.addToLastBoard = addToLastBoard
        self.showContext = showContext
        self.onPopOut = onPopOut
        self.onCloseDetached = onCloseDetached
        self.onEscape = onEscape
        _presentedTitle = State(initialValue: item.title)
        _titleDraft = State(initialValue: item.title)
        _presentedText = State(initialValue: text)
        _transformPipeline = State(initialValue: externalSeed.pipeline)
        _actionResult = State(initialValue: externalSeed.actionResult)
        _describeMode = State(initialValue: externalSeed.describeMode)
        _describedChange = State(initialValue: externalSeed.describedChange)
    }

    var hidesPreview: Bool {
        model.previewsHidden || ClipSafePresentation.requiresMasking(item)
    }

    /// Masked clips show the canonical mask even if malformed legacy/sync
    /// metadata carries a raw preview. The peek is a preview, so cap very long
    /// clips: laying out a huge Text here on every selection change is what froze
    /// navigation on big clips (e.g. a long markdown doc).
    private var bodyText: String {
        let raw =
            ClipSafePresentation.requiresMasking(item)
            ? ClipSafePresentation.masked : presentedText
        return ClipTextPreview.truncated(raw, limit: 4_000)
    }

    // Built in stages (below): one chain this long times out the type checker.
    var body: some View {
        peekStateSync
            .task(id: secretReveal) {
                guard let until = secretReveal.until else { return }
                try? await Task.sleep(for: .seconds(max(0, until.timeIntervalSinceNow)))
                guard !Task.isCancelled else { return }
                endSecretReveal()
            }
            .onReceive(NotificationCenter.default.publisher(for: .ganchoPanelDidHide)) { _ in
                guard !isDetached else { return }
                endSecretReveal()
                // Cleared now: the panel's show handlers read these before the next render.
                showsActionPanel = false
                actionPanelIsOpen = false
                isEditingInline = isInlineEditing
                if describeMode { closeTransform() }
            }
            // Sharing or private mode: a revealed secret masks at once.
            .onChange(of: model.secretRevealAllowed) { _, allowed in
                if !allowed { endSecretReveal() }
            }
            .onChange(of: hidesPreview) { _, hidden in
                if hidden {
                    closeTransform()
                    isEditingTitle = false
                    isEditingText = false
                    isEditingOCR = false
                    actionResult = nil
                    actionIndex = 0
                    // The torn-down editor never hands focus back itself.
                    if focus.wrappedValue == nil { focus.wrappedValue = .peek }
                }
            }
            // The open action panel owns the keyboard like an inline editor does, and
            // so does a detached window's eyedropper: neither may close the window.
            .onChange(
                of: isInlineEditing || showsActionPanel || (isDetached && isPickingColor),
                initial: true
            ) { _, editing in
                isEditingInline = editing
                if !editing, opensShortcutsWhenPanelCloses {
                    opensShortcutsWhenPanelCloses = false
                    model.panel.requestShortcutsToggle()
                }
            }
            .onChange(of: showsActionPanel) { _, open in actionPanelIsOpen = open }
            // A new clip swaps the peek on every arrow; unchanged flags stay unwritten.
            .onDisappear {
                if isEditingInline { isEditingInline = false }
                if actionPanelIsOpen { actionPanelIsOpen = false }
            }
            .task(id: translationAvailabilityRequest) { await refreshTranslationTargets() }
            // The panel's hosting view has no scene phase; re-check pairs on every show.
            .onReceive(NotificationCenter.default.publisher(for: .ganchoPanelDidShow)) { _ in
                guard !isDetached else { return }
                translationRefresh += 1
            }
            .onDisappear { translationTask?.cancel() }
            .onChange(of: presentedText) { _, _ in
                // A rewrite of the previous text must never paste over the edit.
                if describeMode { closeTransform() }
                translationTargets = []
                translationTask?.cancel()
                translationRequestID = UUID()
                isThinking = false
                translationFailed = false
                smartPasteFailed = false
            }
            // Pin and rename reload the preview text; only an edit voids a result.
            .onChange(of: item.contentHash) { _, _ in actionResult = nil }
            .task(id: ClipContentVersion(item)) { await model.thumbnails.ensureLoaded(item) }
            .task(id: item) {
                let membership = await model.boardMembership(for: item)
                guard !Task.isCancelled else { return }
                boardIDs = membership
            }
            .task(id: item.id) { await loadSuggestedBoard() }
            .onChange(of: presentedText, initial: true) { _, text in
                textCounts = ClipPeekMetrics.textCounts(for: text, of: item)
            }
            .task(id: PeekSyncStateKey(id: item.id, status: model.syncStatus)) {
                // A masked clip never shows the chip, so it is not looked up.
                var state: ClipUploadState?
                if !hidesPreview { state = await model.uploadState(for: item) }
                guard !Task.isCancelled else { return }
                syncState = state
            }
            // Outside the peek's key handlers, so they never see the panel's keys.
            .overlay { actionPanelHost }
    }

    @State private var textCounts: ClipPeekMetrics.TextCounts?
    /// Provenance, boards, and sync facts rendered below the preview.
    var informationSection: some View {
        PeekProvenanceHeader(
            item: item,
            textCounts: textCounts,
            // Favorites is the top bar's star, so the section skips it.
            boards: Array(
                model.boards.filter { boardIDs.contains($0.id) && !$0.isSystem }.prefix(3)),
            syncState: syncState,
            disclosure: model.previewsHidden
                ? .kindOnly : hidesPreview ? .masked : .full,
            showsExpiry: !showsSecretHero)
    }

    private var favoriteButton: some View {
        let isFavorite = boardIDs.contains(Pinboard.favoritesID)
        return Button {
            guard let favorites = model.boards.first(where: { $0.id == Pinboard.favoritesID })
            else { return }
            Task {
                _ = await model.setBoardMembership(item, board: favorites, member: !isFavorite)
                boardIDs = await model.boardMembership(for: item)
            }
        } label: {
            Image(systemName: isFavorite ? "star.fill" : "star")
        }
        .ganchoTextButton()
        .accessibilityLabel(Text("Favorites"))
        .accessibilityAddTraits(isFavorite ? .isSelected : [])
        .accessibilityIdentifier("preview-favorite")
    }

    /// The title row doubles as the peek's drag-out handle (the text body
    /// keeps its selection gestures). Untitled clips omit placeholder text so
    /// only the quiet utility actions sit in a compact top bar.
    private var titleRow: some View {
        let hasUserTitle = !presentedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: GanchoTokens.Spacing.xs) {
            if showsSecretHero {
                Text(item.kind.cardName)
                    .panelFont(size: 18, .medium)
                    .accessibilityIdentifier("preview-title")
            } else if hidesPreview {
                // The mask stays as the spoken title; a bar is what shows.
                Text(verbatim: ClipSafePresentation.masked)
                    .panelFont(size: 20, design: .serif)
                    .foregroundStyle(.clear)
                    .frame(width: 180 * typeScale, alignment: .leading)
                    .overlay(alignment: .leading) { RedactionBar(width: 180, weight: .title) }
                    .accessibilityIdentifier("preview-title")
            } else if isEditingTitle {
                TextField("Title", text: $titleDraft)
                    .textFieldStyle(.roundedBorder)
                    .focused($isTitleFieldFocused)
                    .onSubmit { saveTitle() }
                    .accessibilityIdentifier("preview-title-field")
                Button("Save") { saveTitle() }
                    .ganchoTextButton()
                    .disabled(isSavingTitle)
                    .accessibilityIdentifier("preview-save-title")
                Button("Cancel") { cancelTitleEditing() }
                    .keyboardShortcut(.cancelAction)
                    .ganchoTextButton()
                    .disabled(isSavingTitle)
                    .accessibilityIdentifier("preview-cancel-title")
            } else {
                peekTitleView
                Spacer(minLength: GanchoTokens.Spacing.xs)
                Button {
                    beginTitleEditing()
                } label: {
                    Image(systemName: "pencil")
                }
                .ganchoTextButton()
                .help(hasUserTitle ? Text("Edit title") : Text("Add title"))
                .accessibilityLabel(hasUserTitle ? Text("Edit title") : Text("Add title"))
                .accessibilityIdentifier("preview-edit-title")
                favoriteButton
                if canPopOut {
                    Button {
                        popOutCurrentPeek()
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                    }
                    .ganchoTextButton()
                    .help("Pop out (⌘O)")
                    .accessibilityLabel(Text("Pop out"))
                    .accessibilityIdentifier("peek-pop-out")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipDragSource(item)
    }

    /// A title that repeats the body gives way to the body's first line (a path's
    /// filename); paths, URLs and code stay out of the display serif face.
    /// Clips with no title render nothing instead of an "Untitled" placeholder.
    @ViewBuilder private var peekTitleView: some View {
        let trimmed = presentedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if let standIn = ClipTitlePresentation.standIn(
            forTitle: trimmed, firstLine: ClipTitlePresentation.firstLine(of: presentedText),
            kind: item.kind)
        {
            Text(verbatim: standIn)
                .panelFont(size: 16, .medium)
                .foregroundStyle(GanchoTokens.Palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityIdentifier("preview-title")
        } else if !trimmed.isEmpty,
            item.kind == .code || item.kind == .json || item.kind == .url
                || ClipPathParts(text: trimmed) != nil
        {
            Text(verbatim: trimmed)
                .panelFont(size: 16, .medium)
                .foregroundStyle(GanchoTokens.Palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityIdentifier("preview-title")
        } else if !trimmed.isEmpty {
            Text(verbatim: trimmed)
                .panelFont(size: 20, design: .serif)
                .foregroundStyle(GanchoTokens.Palette.ink)
                .lineLimit(1)
                .accessibilityIdentifier("preview-title")
        }
    }
}

// The body's stages, so no single modifier chain outgrows the type checker.
extension ClipPeek {
    private var peekLayout: some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.sm) {
            titleRow
            if titleSaveFailed {
                Text("Couldn’t save the title.")
                    .panelFont(.caption)
                    .foregroundStyle(GanchoTokens.Palette.danger)
            }
            if model.preferences.isPrivateModePaused {
                nonPreviewScrollViewport {
                    PeekPrivateModeNotice()
                        .frame(minHeight: nonPreviewStageMinHeight)
                }
            } else if showsSecretHero {
                nonPreviewScrollViewport {
                    secretSection
                        .frame(minHeight: nonPreviewStageMinHeight)
                }
            } else if hidesPreview {
                nonPreviewScrollViewport {
                    Text(verbatim: ClipSafePresentation.masked)
                        .panelFont(.body)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .accessibilityIdentifier("peek-masked")
                }
            } else {
                ScrollViewReader { scroller in
                    ScrollView {
                        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.sm) {
                            hero
                            if let mergedParts, let parts = item.parts, !isEditingText {
                                PeekPartsControls(
                                    separator: parts.separator, partCount: mergedParts.count,
                                    isBusy: isRewritingParts, choose: rejoinParts,
                                    split: splitParts)
                            }
                            if ocrShowsHere {
                                PeekImageTextSection(
                                    item: item, hoveredLine: $ocrHoveredLine,
                                    copiedLine: $ocrCopiedLine,
                                    revealSecret: isDetached ? .constant(false) : $ocrRevealSecret,
                                    isEditing: $isEditingOCR)
                            }
                            if !transformPipeline.isEmpty {
                                pipelineSection.id(PeekResultSection.pipeline)
                            }
                            if describeMode { describeSection.id(PeekResultSection.describe) }
                            smartFailureNotes
                            if isThinking {
                                Label("Thinking…", systemImage: "sparkles")
                                    .panelFont(.caption)
                                    .foregroundStyle(.secondary)
                                    .symbolEffect(.pulse, options: .repeating)
                                    .transition(GanchoMotion.replace(reduceMotion: reduceMotion))
                                    .accessibilityIdentifier("peek-thinking")
                            } else if let actionResult, !actionResult.isEmpty {
                                resultBox(actionResult)
                                    .id(PeekResultSection.result)
                                    // Unscaled: the box holds a scroll view.
                                    .transition(
                                        GanchoMotion.replaceUnscaled(reduceMotion: reduceMotion))
                            }
                            informationSection
                        }
                        // Room for bottom action buttons' focus ring inside the scroll bounds.
                        .padding(.bottom, GanchoTokens.Spacing.xs)
                        // Scoped to the three things that come and go inside
                        // the peek; a global transaction would also move the
                        // editor and the scroll position.
                        .animation(peekContentAnimation, value: suggestedBoard?.id)
                        .animation(peekContentAnimation, value: isThinking)
                        .animation(peekContentAnimation, value: actionResult)
                    }
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.height
                    } action: { height in
                        recordViewportHeight(height)
                    }
                    // A gutter scroller narrows an aspect-fit image until it stops
                    // overflowing, then hides and lets it grow: a layout loop that freezes the panel.
                    .scrollIndicators(item.kind == .image ? .never : .automatic)
                    // A result lands below a tall clip; its Paste, Copy and Save must not sit under the dock.
                    .onChange(of: shownResult) { _, section in
                        guard let section else { return }
                        withAnimation(peekContentAnimation) {
                            scroller.scrollTo(section, anchor: .bottom)
                        }
                    }
                }
            }
            dock
        }
        .padding(GanchoTokens.Spacing.md)
        // Scroll the content independently so editing, OCR and board chips cannot
        // push the dock outside a compact panel.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var peekKeyHandling: some View {
        peekLayout
            // The peek owns the keyboard while focus == .peek: ↑↓ move among the
            // actions, Enter runs the focused one, ← hands focus back to the list.
            .focusable()
            .focusEffectDisabled()
            .focused(focus, equals: .peek)
            .onKeyPress(.upArrow) {
                guard !yieldsKeys else { return .ignored }
                return moveAction(-1)
            }
            .onKeyPress(.downArrow) {
                guard !yieldsKeys else { return .ignored }
                return moveAction(1)
            }
            .onKeyPress(.leftArrow) {
                guard !isDetached, !yieldsKeys else { return .ignored }
                focus.wrappedValue = .search
                return .handled
            }
            .onKeyPress(.return, phases: .down) { press in
                guard !yieldsKeys else { return .ignored }
                if press.modifiers.contains(.option), press.modifiers.contains(.command) {
                    model.pushToStack(item)
                } else if press.modifiers.contains(.option) {
                    model.paste(item, asPlainText: true)
                } else if press.modifiers.contains(.shift), let result = pendingResult {
                    if !transformPipeline.isEmpty { rememberPipeline() }
                    model.pasteText(
                        result, parts: checkedParts(in: result), sourceID: item.id)
                } else if press.modifiers.contains(.shift), let convert = convertAction {
                    convert.run()
                } else {
                    runFocusedAction()
                }
                return .handled
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "pPbB"), phases: .down) { press in
                // Same modifier semantics as the list's handlers, including ⇧⌘B.
                guard !yieldsKeys, press.modifiers.contains(.command) else { return .ignored }
                if press.characters.lowercased() == "p" {
                    model.togglePin(item)
                } else if press.modifiers.contains(.shift) {
                    addToLastBoard()
                } else {
                    addToBoard()
                }
                return .handled
            }
            // The dock shows ⌘J on Context, which can fold away into Actions.
            .onKeyPress(characters: CharacterSet(charactersIn: "jJ"), phases: .down) { press in
                guard !yieldsKeys, press.modifiers.contains(.command), let showContext else {
                    return .ignored
                }
                showContext()
                return .handled
            }
            // ⌫ arrives as the system Delete command; the undo toast takes it back.
            .onDeleteCommand {
                guard !yieldsKeys else { return }
                model.delete(item)
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "iI"), phases: .down) { press in
                guard !yieldsKeys, press.modifiers.isEmpty, canPickColor else {
                    return .ignored
                }
                isPickingColor.toggle()
                return .handled
            }
            .onKeyPress(.escape) {
                guard !isInlineEditing else { return .ignored }
                // esc puts the eyedropper down, then closes a transform, before it hides the panel.
                if showsActionPanel {
                    closeActionPanel()
                } else if isPickingColor {
                    isPickingColor = false
                } else if isDetached {
                    onCloseDetached?()
                } else if !transformPipeline.isEmpty || actionResult != nil || describeMode {
                    closeTransform()
                } else if let onEscape {
                    onEscape()
                } else {
                    model.panel.hide()
                }
                return .handled
            }
    }

    private var peekStateSync: some View {
        peekKeyHandling
            .onChange(of: focus.wrappedValue) { _, newValue in
                if newValue == .peek { actionIndex = 0 }
                // A click into the search field or the list leaves the action panel. Until
                // its filter settles, focus can land there by itself.
                if newValue != nil, showsActionPanel, settledActionPanel == actionPanelOpenCount {
                    closeActionPanel(restoringFocus: false)
                }
            }
            // Opens while a transform runs too: its verbs stay runnable.
            .onChange(of: transformRequest) { _, _ in openActionPanel() }
            .onChange(of: revealRequest) { _, _ in toggleSecretReveal() }
            .onChange(of: popOutRequest) { _, _ in popOutCurrentPeek() }
            .onChange(of: externalSeedRevision) { _, _ in applyExternalSeed() }
            .task(id: detachedContent) { await refreshSecretGate() }
            // A verb that folds away must not keep the keyboard focus.
            .onChange(of: visibleDockIDs) { _, _ in
                actionIndex = min(actionIndex, max(0, navActions.count - 1))
            }
            // A new request (same clip, run again) starts from a clean section.
            .onChange(of: model.manualOCR.requestID) { _, _ in
                ocrHoveredLine = nil
                ocrCopiedLine = nil
                ocrRevealSecret = false
                isEditingOCR = false
            }
            // The result is transient and lives exactly as long as this clip stays
            // selected: leaving the clip, or hiding the panel, discards it.
            .onDisappear {
                if model.manualOCR.itemID == item.id,
                    isDetached || !model.detachedPeekWindows.isDetached(item.id)
                {
                    model.manualOCR.cancel()
                }
            }
            .onChange(of: item.title) { _, newTitle in
                guard !isEditingTitle else { return }
                presentedTitle = newTitle
                titleDraft = newTitle
            }
            .onChange(of: text) { _, newText in
                presentedText = newText
            }
    }
}

// MARK: - Hero

extension ClipPeek {
    /// The kind-aware hero card: the image with its Live-Text regions, a link's
    /// host and original URL (parsed locally, never fetched), the colour hero,
    /// or the (syntax-tinted) text. The card is neutral: only content brings colour.
    private var hero: some View {
        let shape = RoundedRectangle(cornerRadius: GanchoTokens.Radius.lg, style: .continuous)
        let link = isEditingText ? nil : linkParts
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
                if let link {
                    let markdown = link.markdownLink(title: presentedTitle)
                    PeekLinkHero(
                        parts: link, anatomy: LinkAnatomy(text: link.text), markdown: markdown,
                        isCompact: isShort, copyMarkdown: copyMarkdownLink)
                }
                if let color = colorValue, !isEditingText {
                    PeekColorHero(color: color) { value, label in
                        model.copyColorFormat(value, label: label)
                    }
                }
                heroBody
            }
            .padding(
                link == nil || isShort ? GanchoTokens.Spacing.sm : GanchoTokens.Spacing.md)
            if let suggestedBoard {
                suggestionRow(suggestedBoard)
                    .transition(GanchoMotion.replace(reduceMotion: reduceMotion))
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(GanchoTokens.Palette.controlFill, in: shape)
        .overlay(
            shape.strokeBorder(
                GanchoTokens.Palette.hairline, lineWidth: GanchoTokens.Stroke.hairline)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("peek-hero")
    }

    /// Non-nil only when a link clip's text really parses as a URL with a
    /// host; a `url`-kind clip whose text doesn't (synthetic or edited) keeps
    /// the plain body.
    var linkParts: ClipLinkParts? {
        guard item.kind == .url, !ClipSafePresentation.requiresMasking(item) else { return nil }
        return ClipLinkParts(text: presentedText)
    }

    /// The link peek's Markdown row and the action panel's verb copy the same text.
    func copyMarkdownLink() {
        guard let markdown = linkParts?.markdownLink(title: presentedTitle) else { return }
        model.confirmCopy(model.writeManualText(markdown))
    }

    /// The parts of a merged clip while its text still matches them.
    private var mergedParts: [String]? {
        guard isTextEditable, !hidesPreview, presentedText.count <= 4_000 else { return nil }
        return item.parts?.split(presentedText)
    }

    private func rejoinParts(_ separator: ClipParts.Separator) {
        guard !isRewritingParts else { return }
        isRewritingParts = true
        Task { @MainActor in
            _ = await model.rejoinParts(item, with: separator)
            isRewritingParts = false
        }
    }

    private func splitParts() {
        guard !isRewritingParts else { return }
        isRewritingParts = true
        Task { @MainActor in
            await model.splitParts(item)
            isRewritingParts = false
        }
    }

    var colorValue: ColorValue? {
        guard item.kind == .color, !ClipSafePresentation.requiresMasking(item) else { return nil }
        return ColorValue.parse(presentedText)
    }

    @ViewBuilder private var heroBody: some View {
        if item.kind == .image, !item.isSensitive,
            let thumbnail = model.thumbnails.cached(for: item)
        {
            PeekImageStage(
                item: item, thumbnail: thumbnail, hoveredLine: $ocrHoveredLine,
                copiedLine: $ocrCopiedLine,
                revealSecret: isDetached ? .constant(false) : $ocrRevealSecret,
                isPickingColor: $isPickingColor,
                maxHeight: max(180, viewportHeight - 156))
        } else if isTextEditable {
            ClipTextEditor(
                text: $presentedText, kind: item.kind,
                // The link hero already shows the URL; the editor keeps only
                // its Edit affordance until editing starts.
                readViewHidden: linkParts != nil,
                parts: mergedParts,
                maxHeight: nil,
                onEditingChanged: { editing in
                    isEditingText = editing
                    focus.wrappedValue = editing || showsActionPanel ? nil : .peek
                },
                onSave: { edited in
                    await model.updateClipText(item, text: edited)
                }
            )
            .id(item.id)
        } else if linkParts == nil, colorValue == nil {
            ClipReadOnlyTextPreview(text: bodyText, kind: item.kind)
                .id(item.id)
        }
    }
}

// MARK: - Smart Paste & deterministic transforms

extension ClipPeek {
    var isInlineEditing: Bool {
        isEditingTitle || isEditingText || isEditingOCR || isEditingTransformField
    }

    var peekContentAnimation: Animation? {
        GanchoMotion.smooth(reduceMotion: reduceMotion)
    }

    /// The OCR session belongs to THIS clip and has something to show.
    private var ocrShowsHere: Bool {
        model.manualOCR.itemID == item.id && model.manualOCR.state != .idle
    }

    private func beginTitleEditing() {
        titleDraft = presentedTitle
        titleSaveFailed = false
        // The panel search field normally owns keyboard focus. Relinquish it
        // before presenting the inline editor, then focus the newly inserted
        // field on the next run-loop turn so typing can begin immediately.
        focus.wrappedValue = nil
        isEditingTitle = true
        Task { @MainActor in
            await Task.yield()
            guard isEditingTitle else { return }
            isTitleFieldFocused = true
        }
    }

    private func saveTitle() {
        guard !isSavingTitle else { return }
        isSavingTitle = true
        titleSaveFailed = false
        let draft = titleDraft
        Task {
            let saved = await model.updateClipTitle(item, title: draft)
            isSavingTitle = false
            guard saved else {
                titleSaveFailed = true
                return
            }
            let normalized = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            presentedTitle = normalized
            titleDraft = normalized
            isTitleFieldFocused = false
            isEditingTitle = false
            // Actions may have opened while the save ran.
            focus.wrappedValue = showsActionPanel ? nil : .peek
        }
    }

    private func cancelTitleEditing() {
        titleDraft = presentedTitle
        titleSaveFailed = false
        isTitleFieldFocused = false
        isEditingTitle = false
        focus.wrappedValue = .peek
    }

    /// Smart Paste fits text clips only and never a masked secret. Model-backed
    /// rewrites need Apple Intelligence, but deterministic PII redaction remains
    /// available whenever the user kept the Smart Paste toggle on.
    var canSmartPaste: Bool {
        model.smartPasteAvailable && isTextEditable && !hidesPreview
            && item.kind != .image && item.kind != .fileReference && item.kind != .color
    }

    /// The deterministic transforms fit any text (colour hex included) and
    /// never a masked secret. Deliberately NO availability gate — they work on
    /// every Mac, with Apple Intelligence off.
    var canTransform: Bool {
        !hidesPreview
            && item.kind != .image && item.kind != .fileReference
    }

    private func moveAction(_ delta: Int) -> KeyPress.Result {
        let count = navActions.count
        guard count > 0 else { return .handled }
        actionIndex = (actionIndex + delta + count) % count
        return .handled
    }

    private func runFocusedAction() {
        guard navActions.indices.contains(actionIndex) else { return }
        navActions[actionIndex].run()
    }
}
