import AppKit
import ClipboardCore
import Combine
import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

struct TextRecipeReviewRequest: Identifiable {
    let id = UUID()
    let clipID: UUID
}

struct TextRecipeReview: View {
    let clipID: UUID
    /// A detached window outlives the quick panel, so only the panel's sheet follows it.
    var followsPanel = true
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var records: [StoredTextRecipe] = []
    @State private var draft: TextRecipe?
    @State private var savedDraft: TextRecipe?
    @State private var selectedID = ""
    @State private var pendingSelection: String?
    @State private var actionID = TextActionCatalog.normalizeNewlines
    @State private var part: CombinedTextPart?
    /// What a merged clip's parts became in `result`.
    @State private var resultParts: [String] = []
    @State private var result: String?
    @State private var revision = 0
    @State private var operation: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var loading = true
    @State private var failed = false
    @State private var clipboardChanged = false
    @State private var confirmDiscard = false

    private var storage: (any TextRecipeStoring)? { model.textRecipeStore }
    private var dirty: Bool { draft != savedDraft }
    private var input: String? {
        guard case .text(let text) = part?.content else { return nil }
        return text
    }
    private var valid: Bool { draft.map { (try? $0.validate()) != nil } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Text recipes").panelFont(.headline)
                .accessibilityIdentifier("text-recipe-title")
            Text("Local recipes. Originals stay unchanged; copying and pasting are explicit.")
                .panelFont(
                    .caption)
            Text(
                "Up to eight steps and 1 MiB per input and result; context formatting allows 64 KiB."
            ).panelFont(.caption)
            ScrollView {
                recipeContent
            }.accessibilityIdentifier("text-recipe-content-scroll")
            if failed {
                Text(
                    "Could not complete this operation. Check the definition, sizes and clip availability, then retry."
                )
                .foregroundStyle(GanchoTokens.Palette.danger).panelFont(.caption)
            }
            if clipboardChanged {
                Text("The clipboard changed. Review the result and choose Copy result again.")
                    .foregroundStyle(GanchoTokens.Palette.warningInk).panelFont(.caption)
            }
            HStack {
                Button("Cancel") {
                    cancel()
                    dismiss()
                }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("text-recipe-cancel")
                Spacer()
                if loading || operation != nil { ProgressView().controlSize(.small) }
                Button("Run recipe") { run() }.disabled(!valid || input == nil || operation != nil)
                    .accessibilityIdentifier("text-recipe-run")
                Button("Paste result") { deliver(paste: true) }
                    .disabled(result == nil || operation != nil)
                    .accessibilityIdentifier("text-recipe-paste")
                Button("Copy result") { deliver(paste: false) }.keyboardShortcut(.defaultAction)
                    .ganchoButtonStyle(.primary)
                    .disabled(result == nil || operation != nil)
                    .accessibilityIdentifier("text-recipe-copy")
            }
            .buttonStyle(GanchoButtonStyle(.secondary))
        }.padding(20).frame(minWidth: 680, idealWidth: 680, minHeight: 560)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("text-recipe-review")
            .task { await load() }
            .confirmationDialog("Discard unsaved recipe changes?", isPresented: $confirmDiscard) {
                Button("Discard", role: .destructive) {
                    if let pendingSelection { applySelection(pendingSelection) }
                    pendingSelection = nil
                }
                Button("Cancel", role: .cancel) { pendingSelection = nil }
            }
            // The result depends only on the steps; renaming keeps it.
            .onChange(of: draft?.steps) { _, _ in cancel() }
            // Private Mode or an unrevealed screen share hides recipe results too.
            .onChange(of: model.previewsHidden) { _, hidden in
                if hidden {
                    cancel()
                    dismiss()
                }
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: NSWindow.didChangeOcclusionStateNotification)
            ) { _ in
                if followsPanel, !model.panel.isVisible {
                    cancel()
                    part = nil
                    dismiss()
                }
            }
            .onDisappear {
                cancel()
                part = nil
                result = nil
                draft = nil
                savedDraft = nil
            }
    }

    private var recipeContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("Recipe", selection: Binding(get: { selectedID }, set: { select($0) })) {
                    Text("Choose a recipe").tag("")
                    ForEach(records) { record in
                        Text(title(record)).tag(record.id)
                    }
                }.accessibilityIdentifier("text-recipe-picker")
                Button("New recipe") { selectNew() }.disabled(dirty || loading || operation != nil)
                    .accessibilityIdentifier("text-recipe-new")
                Button("Delete") { remove() }.disabled(selectedID.isEmpty || operation != nil)
                    .accessibilityIdentifier("text-recipe-delete")
                if missingPresets {
                    Button("Restore default recipes") { restorePresets() }
                        .disabled(dirty || operation != nil)
                        .accessibilityIdentifier("text-recipe-restore-defaults")
                }
            }
            if draft != nil {
                editor
            } else if !selectedID.isEmpty {
                Text("This definition is damaged. Other recipes are unaffected; you can delete it.")
                    .foregroundStyle(GanchoTokens.Palette.warningInk)
            }
            if !model.preferences.isPrivateModePaused, let input {
                HStack(alignment: .top) {
                    preview("Before", input, identifier: "text-recipe-before")
                    preview("After", result ?? "", identifier: "text-recipe-after")
                }
                Text(
                    "Previews show up to 8,000 characters. Copy and Paste deliver the complete result."
                )
                .panelFont(.caption).foregroundStyle(.secondary)
            } else if !loading {
                Text("This clip is unavailable, protected or not text-backed.").foregroundStyle(
                    GanchoTokens.Palette.warningInk)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(
                "Recipe name",
                text: Binding(
                    get: { draft?.name ?? "" }, set: { draft?.name = $0 })
            )
            .accessibilityIdentifier("text-recipe-name")
            ForEach(Array((draft?.steps ?? []).enumerated()), id: \.element.id) { index, step in
                HStack {
                    Text(actionTitle(step)).lineLimit(1)
                    Spacer()
                    Button("Move up") { move(index, by: -1) }.disabled(index == 0)
                        .accessibilityHint(Text(verbatim: actionTitle(step)))
                        .accessibilityIdentifier("text-recipe-move-up-button")
                    Button("Move down") { move(index, by: 1) }
                        .accessibilityHint(Text(verbatim: actionTitle(step)))
                        .accessibilityIdentifier("text-recipe-move-down-button")
                        .disabled(index + 1 == draft?.steps.count)
                    Button("Remove") { draft?.steps.remove(at: index) }
                        .accessibilityHint(Text(verbatim: actionTitle(step)))
                        .accessibilityIdentifier("text-recipe-remove-step-button")
                }
                .panelFont(.caption)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text(verbatim: actionTitle(step)))
            }
            HStack {
                Picker("Action", selection: $actionID) {
                    ForEach(TextActionCatalog.descriptors) { descriptor in
                        Text(LocalizedStringKey(descriptor.title)).tag(descriptor.id)
                    }
                }.accessibilityIdentifier("text-recipe-action-picker")
                Button("Add step") { draft?.steps.append(TextActionStep(actionID: actionID)) }
                    .disabled((draft?.steps.count ?? 0) >= TextRecipe.maximumSteps)
                    .accessibilityIdentifier("text-recipe-add-step")
                Button("Save recipe") { save() }.disabled(!valid || !dirty || storage == nil)
                    .accessibilityIdentifier("text-recipe-save")
            }
            if let savedID = UUID(uuidString: selectedID), !dirty {
                ShortcutRecorder(
                    "Shortcut:", name: .recipe(savedID),
                    accessibilityIdentifier: "text-recipe-shortcut")
            }
            if !valid {
                Text(
                    "Use a name of up to 80 characters and one to eight supported steps. Unknown versions cannot run."
                )
                .foregroundStyle(GanchoTokens.Palette.warningInk).panelFont(.caption)
            }
        }.disabled(operation != nil)
    }
    private func preview(
        _ title: LocalizedStringKey, _ text: String, identifier: String
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: GanchoTokens.Radius.sm, style: .continuous)
        return VStack(alignment: .leading) {
            Text(title).panelFont(.subheadline)
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                Text(verbatim: TextRecipePreview.make(text)).panelFont(.body).textSelection(
                    .disabled
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(GanchoTokens.Spacing.xs)
            }
            .background(GanchoTokens.Palette.controlFill, in: shape)
            .overlay(
                shape.strokeBorder(
                    GanchoTokens.Palette.hairline,
                    lineWidth: GanchoTokens.Stroke.hairline
                )
                .allowsHitTesting(false)
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(identifier)
        }.frame(maxWidth: .infinity, minHeight: 120, maxHeight: 180)
    }
    private func title(_ record: StoredTextRecipe) -> String {
        guard let recipe = record.recipe else { return String(localized: "Damaged recipe") }
        if isUntouchedPreset(recipe) {
            return String(localized: String.LocalizationValue(recipe.name))
        }
        return recipe.name
    }
    private func actionTitle(_ step: TextActionStep) -> String {
        guard
            let descriptor = TextActionCatalog.descriptors.first(where: { $0.id == step.actionID })
        else {
            return String(localized: "Unsupported action")
        }
        return String(localized: String.LocalizationValue(descriptor.title))
    }
    private func cancel() {
        generation = UUID()
        operation?.cancel()
        operation = nil
        result = nil
        clipboardChanged = false
    }
    private func select(_ id: String) {
        guard operation == nil else { return }
        if dirty {
            pendingSelection = id
            confirmDiscard = true
        } else {
            applySelection(id)
        }
    }
    private func applySelection(_ id: String) {
        cancel()
        selectedID = id
        var recipe = records.first(where: { $0.id == id })?.recipe
        // An untouched preset shows the same localized name the picker uses.
        if let preset = recipe, isUntouchedPreset(preset) {
            recipe?.name = String(localized: String.LocalizationValue(preset.name))
        }
        draft = recipe
        savedDraft = recipe
    }
    private var missingPresets: Bool {
        !loading
            && TextRecipePresets.all.contains { preset in
                !records.contains { $0.id == preset.id.uuidString }
            }
    }
    private func isUntouchedPreset(_ recipe: TextRecipe) -> Bool {
        TextRecipePresets.all.contains { $0.id == recipe.id && $0.name == recipe.name }
    }
    private func selectNew() {
        cancel()
        selectedID = ""
        savedDraft = nil
        draft = TextRecipe(name: "", steps: [TextActionStep(actionID: actionID)])
    }
    private func move(_ index: Int, by offset: Int) {
        guard var recipe = draft, recipe.steps.indices.contains(index + offset) else { return }
        recipe.steps.swapAt(index, index + offset)
        draft = recipe
    }
    private func load() async {
        let request = generation
        defer { loading = false }
        do {
            guard let storage, let reader = model.textReuseReader else {
                failed = true
                return
            }
            let loadedRecords = try await storage.textRecipes()
            let loadedPart = try await CombinedTextService().load(ids: [clipID], from: reader).first
            guard !Task.isCancelled, generation == request,
                !model.preferences.isPrivateModePaused, !model.isDeletionPending(clipID)
            else { return }
            records = loadedRecords
            part = loadedPart
            if selectedID.isEmpty, !dirty, let first = records.first { applySelection(first.id) }
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, generation == request else { return }
            failed = true
        }
    }
    private func save() {
        guard let draft, let storage else { return }
        failed = false
        let request = generation
        operation = Task {
            do {
                try await storage.saveTextRecipe(draft)
                await model.registerRecipeShortcuts()
                let refreshed = try await storage.textRecipes()
                guard !Task.isCancelled, generation == request else { return }
                records = refreshed
                selectedID = draft.id.uuidString
                savedDraft = draft
                operation = nil
            } catch is CancellationError {} catch {
                guard !Task.isCancelled, generation == request else { return }
                failed = true
                operation = nil
            }
        }
    }
    private func restorePresets() {
        guard let storage else { return }
        cancel()
        failed = false
        let request = generation
        operation = Task {
            do {
                try await storage.restoreTextRecipePresets()
                let refreshed = try await storage.textRecipes()
                guard !Task.isCancelled, generation == request else { return }
                records = refreshed
                operation = nil
            } catch is CancellationError {} catch {
                guard !Task.isCancelled, generation == request else { return }
                failed = true
                operation = nil
            }
        }
    }
    private func remove() {
        guard let storage else { return }
        let id = selectedID
        cancel()
        failed = false
        let request = generation
        operation = Task {
            do {
                try await storage.deleteTextRecipe(id: id)
                if let deleted = UUID(uuidString: id) { model.recipeDeleted(deleted) }
                let refreshed = try await storage.textRecipes()
                guard !Task.isCancelled, generation == request else { return }
                records = refreshed
                operation = nil
                applySelection("")
            } catch is CancellationError {} catch {
                guard !Task.isCancelled, generation == request else { return }
                failed = true
                operation = nil
            }
        }
    }
}

extension TextRecipeReview {
    private func run() {
        guard let draft, let input else { return }
        cancel()
        failed = false
        revision = model.copier.revision
        let request = generation
        operation = Task {
            do {
                let output = try await TextRecipeExecutor().run(draft, on: input)
                let kept = await part?.keptTexts(in: output, by: draft) ?? []
                guard !Task.isCancelled, generation == request else { return }
                result = output
                resultParts = kept
                operation = nil
            } catch {
                guard !Task.isCancelled, generation == request else { return }
                failed = true
                operation = nil
            }
        }
    }
    /// Copy and Paste share the revalidation: the clip, privacy and deletion
    /// state, and an unchanged clipboard, checked right before delivery.
    private func deliver(paste: Bool) {
        guard let result, let part, let reader = model.textReuseReader else { return }
        let steps = draft?.steps.map(\.actionID) ?? []
        failed = false
        let request = generation
        operation = Task {
            do {
                let outcome = try await TextRecipeDelivery.copy(
                    result: result, expected: part, from: reader,
                    clipboardUnchanged: { model.copier.revision == revision },
                    isAllowed: {
                        !model.preferences.isPrivateModePaused && !model.isDeletionPending(clipID)
                    },
                    write: { text in
                        model.rememberLastTransform(steps)
                        if paste {
                            model.pasteText(text, parts: resultParts, sourceID: clipID)
                            return
                        }
                        model.writeTextToPasteboard(text, parts: resultParts)
                    })
                try Task.checkCancellation()
                operation = nil
                switch outcome {
                case .copied: dismiss()
                case .clipboardChanged:
                    clipboardChanged = true
                    revision = model.copier.revision
                case .selectionChanged, .blocked:
                    cancel()
                    failed = true
                }
            } catch is CancellationError {} catch {
                guard !Task.isCancelled, generation == request else { return }
                failed = true
                operation = nil
            }
        }
    }
}
