import ClipboardCore
import GanchoAI
import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

extension ClipPeek {
    var defaultFocus: PanelFocus { isDetached ? .peek : .search }

    var canPopOut: Bool {
        !isDetached && !isInlineEditing && !hidesPreview && !showsSecretHero
            && !ClipSafePresentation.requiresMasking(item) && !revealsSecret
            && onPopOut != nil
    }

    var detachedContent: DetachedPeekContent {
        DetachedPeekContent(text: presentedText, seed: currentTransformSeed)
    }

    /// A detached window closes once its text or a transform of it reads as a secret.
    func refreshSecretGate() async {
        let content = detachedContent
        let secret = await model.revealsSecret(content)
        guard !Task.isCancelled else { return }
        revealsSecret = secret
        secretGateContent = content
        if isDetached, secret { onCloseDetached?() }
    }

    var masksTransformOutput: Bool {
        guard !model.secretRevealAllowed || isDetached else { return false }
        if revealsSecret { return true }
        return !currentTransformSeed.isEmpty && secretGateContent != detachedContent
    }

    private func localized(_ resource: LocalizedStringResource) -> String {
        var resource = resource
        resource.locale = locale
        return String(localized: resource)
    }

    private func localizedKey(_ key: String) -> String {
        localized(LocalizedStringResource(String.LocalizationValue(key)))
    }

    var currentTransformSeed: DetachedPeekTransformSeed {
        DetachedPeekTransformSeed(
            pipeline: transformPipeline,
            actionResult: actionResult,
            describeMode: describeMode,
            describedChange: describedChange)
    }

    func popOutCurrentPeek() {
        guard canPopOut, let onPopOut else { return }
        closeActionPanel(restoringFocus: false)
        actionPanelIsOpen = false
        onPopOut(currentTransformSeed, presentedText)
    }

    func applyExternalSeed() {
        guard isDetached, externalSeedRevision > 0, !externalSeed.isEmpty else { return }
        translationTask?.cancel()
        translationTask = nil
        translationRequestID = UUID()
        describeRequest = UUID()
        isThinking = false
        smartPasteFailed = false
        translationFailed = false
        showsActionPanel = false
        actionPanelIsOpen = false
        transformPipeline = externalSeed.pipeline
        actionResult = externalSeed.actionResult
        describeMode = externalSeed.describeMode
        describedChange = externalSeed.describedChange
    }

    /// The dock's Actions entry: a click or ⌘K opens the action panel.
    var actionsButton: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return Button {
            // The click itself moved focus into the peek; typing belongs to the active pane.
            openActionPanel(returningTo: defaultFocus)
        } label: {
            HStack(spacing: 6) {
                Text("Actions").panelFont(size: 12.5, .regular).lineLimit(1)
                KeyCap("⌘K").accessibilityHidden(true)
            }
            .padding(.horizontal, 7)
            .frame(height: PeekActionButton.dockHeight * typeScale)
            .foregroundStyle(GanchoTokens.Palette.ink)
            .overlay(
                shape.strokeBorder(
                    GanchoTokens.Palette.hairline, lineWidth: GanchoTokens.Stroke.hairline)
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .fixedSize()
        // Verbs stay reachable while a transform runs; only new transforms wait.
        .accessibilityValue(Text(verbatim: "⌘K"))
        .accessibilityIdentifier("transform-button")
    }

    /// An inline editor or the action panel takes the keys, not the dock behind it.
    var yieldsKeys: Bool { isInlineEditing || showsActionPanel }

    /// Stays mounted: an observer inside the closing panel would shut a quick reopen.
    var actionPanelHost: some View {
        ZStack { actionPanelLayer }
            .animation(peekContentAnimation, value: showsActionPanel)
            // esc in the search field closes the panel from outside.
            .onChange(of: actionPanelIsOpen) { _, open in
                if !open, showsActionPanel { closeActionPanel() }
            }
    }

    /// The action panel, anchored to the peek's top-trailing corner; a click beside it closes it.
    @ViewBuilder var actionPanelLayer: some View {
        if showsActionPanel {
            let actions = dockActions
            let opening = actionPanelOpenCount
            ZStack(alignment: .topTrailing) {
                ActionPanelScrim(onClose: { closeActionPanel() })
                PeekActionPanel(
                    groups: panelGroups(actions),
                    title: { transformTitle($0) }, groupTitle: groupTitle,
                    groupCount: groupCount,
                    symbol: { transformSymbol($0, dock: actions) },
                    key: { rowKey($0, dock: actions) }, footnote: panelFootnote,
                    isEnabled: canRun,
                    isOpen: { showsActionPanel && actionPanelOpenCount == opening },
                    onFilterSettled: { hasKeyboard in
                        settledActionPanel = opening
                        if !hasKeyboard, focus.wrappedValue != nil {
                            closeActionPanel(restoringFocus: false)
                        }
                    },
                    onSelect: { runTransformRow($0, dock: actions) },
                    onClose: { closeActionPanel() },
                    onClickOutside: {
                        // Never the peek it came from: its keys paste and delete.
                        actionPanelReturnFocus = defaultFocus
                        closeActionPanel()
                    }
                )
                .padding(.vertical, 10)
                .padding(.horizontal, 14)
                // A reopen during the closing transition would revive the old panel,
                // whose focus task never runs again.
                .id(actionPanelOpenCount)
            }
            // Unscaled: the panel holds a text field and a scroll view.
            .transition(
                GanchoMotion.replaceUnscaled(reduceMotion: reduceMotion)
                    .combined(with: AnyTransition(InertWhileClosing())))
        }
    }

    /// `returnFocus` overrides where the keyboard goes back to; nil keeps where it is now.
    func openActionPanel(returningTo returnFocus: PanelFocus? = nil) {
        guard !showsActionPanel else { return }
        actionPanelReturnFocus = returnFocus ?? focus.wrappedValue ?? defaultFocus
        // Released first, or the panel's own focus keeps the search field and takes esc.
        focus.wrappedValue = nil
        actionPanelOpenCount &+= 1
        showsActionPanel = true
    }

    /// Hands the keyboard back to where it was, unless the row just run took it.
    func closeActionPanel(restoringFocus: Bool = true) {
        showsActionPanel = false
        guard restoringFocus else { return }
        Task { @MainActor in
            await Task.yield()
            guard focus.wrappedValue == nil, !isInlineEditing else { return }
            focus.wrappedValue = actionPanelReturnFocus
        }
    }

    var pipelineSection: some View {
        PeekTransformPipeline(
            pipeline: $transformPipeline, source: presentedText, chain: transformChain,
            stepSections: TransformCatalog.stepSections(for: transformChain.outputKind),
            title: { localizedKey($0.title) },
            paste: { result in
                rememberPipeline()
                model.pasteText(
                    result, parts: checkedParts(in: result), sourceID: item.id)
            },
            copy: { result in
                rememberPipeline()
                model.copyText(result, parts: checkedParts(in: result))
            },
            saveRecipe: { saveRecipe(named: $0) },
            close: closeTransform, isEditing: $isEditingTransformField,
            isDetached: isDetached,
            masksOutput: masksTransformOutput,
            onPopOut: canPopOut ? { popOutCurrentPeek() } : nil)
    }

    /// What ⇧⏎ pastes: the pipeline's result, or the result box's.
    var pendingResult: String? {
        guard !hidesPreview else { return nil }
        if describeMode { return describedChange?.output }
        if let result = transformChain.result { return result }
        guard let actionResult, !actionResult.isEmpty else { return nil }
        return actionResult
    }

    /// The pieces of a merged clip to check in `result`: as they were, and as
    /// the pipeline left them.
    func checkedParts(in result: String) -> [String] {
        // A saved edit shows before the item loses its boundaries, which then
        // only match the text it had.
        let parts = item.parts?.split(presentedText) ?? item.parts?.split(text) ?? []
        return ClipParts.kept(
            parts + parts.map { transformPipeline.evaluate(on: $0).lastValidOutput }, in: result)
    }

    /// The pipeline that just delivered is what ⌃⌘V repeats.
    func rememberPipeline() {
        model.rememberLastTransform(transformPipeline.steps.map(\.recipeActionID))
    }

    private func saveRecipe(named name: String) {
        let recipe = transformPipeline.recipe(named: name)
        Task {
            guard let store = model.textRecipeStore else { return }
            do {
                try await store.saveTextRecipe(recipe)
                await model.registerRecipeShortcuts()
                model.toasts.show(GanchoToast(message: "Saved as a recipe"))
            } catch {
                model.toasts.show(
                    GanchoToast(message: "Couldn’t save the recipe.", style: .warning))
            }
        }
    }

    func closeTransform() {
        transformPipeline = TransformPipeline()
        translationTask?.cancel()
        translationTask = nil
        translationRequestID = UUID()
        actionResult = nil
        smartPasteFailed = false
        translationFailed = false
        describeMode = false
        describedChange = nil
        describeRequest = UUID()
        isThinking = false
    }

    var describeSection: some View {
        PeekDescribeChange(
            result: describedChange, isThinking: isThinking,
            savedPrompts: model.savedChangePrompts,
            run: runDescribe,
            paste: { result in
                model.pasteText(
                    result, parts: checkedParts(in: result), sourceID: item.id)
            },
            copy: { result in
                model.copyText(result, parts: checkedParts(in: result))
            },
            savePrompt: { prompt in
                if model.saveChangePrompt(prompt) {
                    model.toasts.show(GanchoToast(message: "Prompt saved"))
                } else {
                    model.toasts.show(
                        GanchoToast(
                            message:
                                "This prompt can’t be saved: it holds a secret or is too long.",
                            style: .warning))
                }
            },
            close: closeTransform, isEditing: $isEditingTransformField,
            masksOutput: masksTransformOutput,
            onPopOut: canPopOut ? { popOutCurrentPeek() } : nil)
    }

    /// Runs one change request; a newer request or a close drops a late answer.
    func runDescribe(_ prompt: String) {
        let request = UUID()
        describeRequest = request
        let input = presentedText
        describedChange = nil
        isThinking = true
        Task {
            let output = await model.describeChange(input, change: prompt)
            guard describeRequest == request else { return }
            isThinking = false
            if let output {
                describedChange = DescribedChange(prompt: prompt, input: input, output: output)
            } else {
                model.toasts.show(
                    GanchoToast(message: "Couldn’t run that — try again.", style: .warning))
            }
        }
    }

    /// The clip's verbs first, then what it can be turned into.
    private func panelGroups(_ dock: [PeekAction]) -> [TransformGroup] {
        let clip = TransformCatalog.clipGroup(
            dockIDs: dock.map(\.id), markdownLink: linkParts != nil && !hidesPreview,
            openURL: ClipQuickOpenTarget.canOfferOpenURL(item: item, previewsHidden: hidesPreview),
            revealInFinder: ClipQuickOpenTarget.canOfferRevealInFinder(
                item: item, previewsHidden: hidesPreview),
            popOut: canPopOut, shortcuts: !isDetached && !isInlineEditing,
            deletes: !isInlineEditing)
        return [clip] + (offersTransforms ? transformGroups : [])
    }

    /// The pipeline over the clip, evaluated once per change of either.
    var transformChain: TransformChain {
        chainMemo.chain(transformPipeline, source: presentedText, sourceKind: item.kind)
    }

    private var transformGroups: [TransformGroup] {
        guard canTransform || canSmartPaste else { return [] }
        let kind = transformChain.outputKind
        var groups = TransformCatalog.groups(
            kind: kind,
            includesRecipes: isTextEditable && !hidesPreview && model.fullStore != nil,
            smartPaste: canSmartPaste, modelAvailable: model.smartPasteModelAvailable,
            translationCodes: translationTargets.filter(\.isAvailable).map(\.code),
            describeChange: model.canDescribeChange(presentedText),
            savedPrompts: model.savedChangePrompts)
        // A clip that only reaches Smart paste (a colour) keeps its transforms off.
        // While chaining, the rest of the dev actions stay one search away.
        if !transformPipeline.isEmpty, canTransform {
            let extra = TransformCatalog.moreDevActionsGroup(excludingKind: kind)
            let textIndex = groups.firstIndex { $0.kind == .text }.map { $0 + 1 } ?? 0
            if !extra.rows.isEmpty { groups.insert(extra, at: textIndex) }
        }
        return canTransform ? groups : groups.filter { $0.kind == .smartPaste }
    }

    private func transformTitle(_ row: TransformRow) -> String {
        switch row {
        case .verb(let verb): verbTitle(verb)
        case .recipes: localized("Text recipes…")
        case .step(let step): localizedKey(step.title)
        case .smartPaste(let action): localizedKey(action.titleKey)
        case .translate(let code):
            localized("Translate to \(LanguageName.localized(code: code, locale: locale))")
        case .describeChange: localized("Describe the change…")
        case .savedPrompt(let prompt): prompt
        }
    }

    private func verbTitle(_ verb: ClipVerb) -> String {
        switch verb {
        case .paste: pasteVerbTitle
        case .pastePlain: localized("Paste plain")
        case .copy: localized("Copy")
        case .convert: localized("Convert")
        case .stack: localized("Add to paste stack")
        case .pin: localized(item.isPinned ? "Unpin" : "Pin")
        case .board: localized("Add to board…")
        case .context: localized("Show context")
        case .imageText: localized("Copy text from image")
        default: panelOnlyVerbTitle(verb)
        }
    }

    private func panelOnlyVerbTitle(_ verb: ClipVerb) -> String {
        switch verb {
        case .openURL: localized("Open in browser")
        case .revealInFinder: localized("Reveal in Finder")
        case .markdownLink: localized("Copy as Markdown link")
        case .popOut: localized("Pop out")
        case .shortcuts: localized("Keyboard shortcuts")
        case .delete: localized("Delete")
        default: ""
        }
    }

    private var pasteVerbTitle: String {
        switch model.pasteTarget.label {
        case .pasteInto(let app): localized("Paste into \(app)")
        case .paste: localized("Paste")
        case .copy: localized("Copy")
        }
    }

    /// The row's key outside the panel: its dock button's, or ⌫ for Delete.
    private func rowKey(_ row: TransformRow, dock: [PeekAction]) -> String? {
        guard case .verb(let verb) = row else { return nil }
        if verb == .openURL { return "⇧⌘O" }
        if verb == .revealInFinder { return "⇧⌘R" }
        if verb == .delete { return "⌫" }
        if verb == .popOut { return "⌘O" }
        if verb == .shortcuts { return "⌘/" }
        return dock.first { $0.id == verb.dockID }?.shortcut
    }

    /// The on-device extras the panel really offers, for its footer.
    private var panelFootnote: String {
        let rows = offersTransforms ? transformGroups.flatMap(\.rows) : []
        var names: [String] = []
        if rows.contains(.recipes) { names.append(localized("recipes")) }
        if rows.contains(where: {
            switch $0 {
            case .smartPaste, .describeChange, .savedPrompt: true
            default: false
            }
        }) {
            names.append(localized("smart paste"))
        }
        if rows.contains(where: { if case .translate = $0 { true } else { false } }) {
            names.append(localized("translate"))
        }
        return names.formatted(.list(type: .and, width: .narrow).locale(locale))
    }

    private func groupTitle(_ group: TransformGroup) -> Text {
        switch group.kind {
        case .clip: Text("Clip")
        case .clipKind(let clipKind): Text(clipKind.cardName)
        case .text: Text("Text")
        case .moreDevActions: Text("More dev actions")
        case .recipes: Text("Recipes")
        case .smartPaste: Text("Smart paste · on-device")
        }
    }

    private func groupCount(_ group: TransformGroup) -> Int? {
        switch group.kind {
        case .text, .moreDevActions: group.rows.count
        default: nil
        }
    }

    private func transformSymbol(_ row: TransformRow, dock: [PeekAction]) -> String {
        switch row {
        case .verb(let verb): verbSymbol(verb, dock: dock)
        case .recipes: "list.bullet.rectangle"
        case .step(.text(let transform)): textTransformSymbol(transform)
        case .step(.dev(let id)): devActionSymbol(id)
        case .smartPaste(let action): action.symbolName
        case .translate: "globe"
        case .describeChange: "text.bubble"
        case .savedPrompt: "bookmark"
        }
    }

    private func textTransformSymbol(_ transform: PasteTransform) -> String {
        switch transform {
        case .plainText: "doc.plaintext"
        case .lowercase, .uppercase, .titleCase: "textformat"
        case .trimmed, .collapseSpaces: "scissors"
        case .singleLine: "text.line.first.and.arrowtriangle.forward"
        case .sortLines: "arrow.up.arrow.down"
        case .dedupeLines: "line.3.horizontal.decrease"
        case .urlEncode, .urlDecode: "percent"
        case .sha256Hex: "number.square"
        }
    }

    private static let devActionSymbols: [DevActions.ActionID: String] = [
        .decodeJWT: "key.horizontal",
        .jsonPretty: "curlybraces",
        .jsonMinify: "curlybraces",
        .jsonSortKeys: "curlybraces",
        .jsonEscape: "curlybraces",
        .jsonUnescape: "curlybraces",
        .base64Encode: "arrow.left.arrow.right.square",
        .base64Decode: "arrow.left.arrow.right.square",
        .parseURL: "link",
        .convertColor: "paintpalette",
        .uuidFormats: "number",
        .sha256Hex: "number.square",
        .sha1Hex: "number.square",
        .md5Hex: "number.square",
        .urlEncode: "percent",
        .urlDecode: "percent",
        .caseConvert: "textformat",
        .epochToDate: "calendar.badge.clock",
        .dateToEpoch: "calendar.badge.clock",
        .sortLines: "arrow.up.arrow.down",
        .dedupeLines: "line.3.horizontal.decrease",
        .reverseLines: "arrow.uturn.up",
        .countStats: "chart.bar.doc.horizontal",
        .htmlEntityEncode: "chevron.left.forwardslash.chevron.right",
        .htmlEntityDecode: "chevron.left.forwardslash.chevron.right",
        .slugify: "link.badge.plus",
        .numberBaseConvert: "function"
    ]

    private func devActionSymbol(_ id: DevActions.ActionID) -> String {
        Self.devActionSymbols[id] ?? "chevron.left.forwardslash.chevron.right"
    }

    private func verbSymbol(_ verb: ClipVerb, dock: [PeekAction]) -> String {
        switch verb {
        case .openURL: "globe"
        case .revealInFinder: "folder"
        case .markdownLink: "link"
        case .popOut: "arrow.up.right.square"
        case .shortcuts: "keyboard"
        case .delete: "trash"
        default: dock.first { $0.id == verb.dockID }?.symbol ?? "circle"
        }
    }

    /// While a transform runs, only clip verbs run; new transforms wait.
    /// A full chain takes no step, so its step rows read as disabled.
    private func canRun(_ row: TransformRow) -> Bool {
        if case .step = row, !transformChain.acceptsStep { return false }
        return !isThinking || row.isVerb
    }

    /// Adds a step to the chain.
    private func chainStep(_ step: TransformStep) {
        guard transformPipeline.chain(step, on: presentedText) else { return }
        actionResult = nil
        smartPasteFailed = false
        translationFailed = false
    }

    /// A verb runs what its dock button or key runs.
    private func runTransformRow(_ row: TransformRow, dock: [PeekAction]) {
        guard canRun(row) else { return }
        closeActionPanel(restoringFocus: !row.focusesOwnField)
        switch row {
        case .verb(let verb):
            runVerb(verb, dock: dock)
        case .recipes:
            recipeRequest = TextRecipeReviewRequest(clipID: item.id)
        case .step(let step):
            chainStep(step)
        case .smartPaste(let action):
            transformPipeline = TransformPipeline()
            runSmartPaste(action)
        case .translate(let code):
            transformPipeline = TransformPipeline()
            runTranslate(to: Locale.Language(identifier: code))
        case .describeChange:
            closeTransform()
            describeMode = true
        case .savedPrompt(let prompt):
            closeTransform()
            describeMode = true
            runDescribe(prompt)
        }
    }

    private func runVerb(_ verb: ClipVerb, dock: [PeekAction]) {
        switch verb {
        case .openURL: model.openInBrowser(item, dismissesMainPanel: !isDetached)
        case .revealInFinder: model.revealInFinder(item, dismissesMainPanel: !isDetached)
        case .markdownLink: copyMarkdownLink()
        case .popOut: popOutCurrentPeek()
        case .shortcuts: opensShortcutsWhenPanelCloses = true
        case .delete: if !isInlineEditing { model.delete(item) }
        default: dock.first { $0.id == verb.dockID }?.run()
        }
    }
}

/// The transform output the peek scrolls to when it appears.
enum PeekResultSection: Hashable {
    case pipeline, describe, result
}

extension ClipPeek {
    var shownResult: PeekResultSection? {
        if describeMode { return describedChange == nil ? nil : .describe }
        if !transformPipeline.isEmpty { return .pipeline }
        if let actionResult, !actionResult.isEmpty, !isThinking { return .result }
        return nil
    }

    /// A one-off action's output with its Paste and Copy.
    func resultBox(_ result: String) -> some View {
        let displayed = masksTransformOutput ? ClipSafePresentation.masked : result
        return VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xxs) {
            ScrollView {
                Text(verbatim: displayed)
                    .accessibilityIdentifier("intelligence-result-text")
                    .panelFont(.body, design: .monospaced)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: isDetached ? 280 : 140)
            HStack(spacing: GanchoTokens.Spacing.xxs) {
                ActionButton("Paste", systemImage: "doc.on.clipboard", identifier: "paste-result") {
                    model.pasteText(
                        result, parts: checkedParts(in: result), sourceID: item.id)
                }
                ActionButton("Copy result", systemImage: "doc.on.doc", identifier: "copy-result") {
                    model.copyText(result, parts: checkedParts(in: result))
                }
            }
        }
    }
}

/// Subtle backdrop scrim behind the action panel so it separates cleanly from the peek.
private struct ActionPanelScrim: View {
    let onClose: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Color.black.opacity(colorScheme == .dark ? 0.22 : 0.08)
            .contentShape(.rect)
            .onTapGesture { onClose() }
            .accessibilityHidden(true)
    }
}

/// A closing layer must not swallow the clicks meant for the peek under it.
private struct InertWhileClosing: Transition {
    func body(content: Content, phase: TransitionPhase) -> some View {
        content.allowsHitTesting(phase != .didDisappear)
    }
}

extension TransformRow {
    /// Clip verbs stay runnable while a transform is in flight.
    fileprivate var isVerb: Bool {
        if case .verb = self { return true }
        return false
    }

    /// The board picker, a change request and the recipes sheet take the keyboard.
    fileprivate var focusesOwnField: Bool {
        switch self {
        case .verb(.board), .describeChange, .savedPrompt, .recipes: true
        default: false
        }
    }
}
