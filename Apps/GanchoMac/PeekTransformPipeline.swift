import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// The Transform pipeline: the steps in order (drag to reorder, × to remove,
/// + step to chain), the text before and what will paste after.
struct PeekTransformPipeline: View {
    @Binding var pipeline: TransformPipeline
    let source: String
    let chain: TransformChain
    let stepSections: [TransformCatalog.StepSection]
    let title: (TransformStep) -> String
    let paste: (String) -> Void
    let copy: (String) -> Void
    let saveRecipe: (String) -> Void
    let close: () -> Void
    @Binding var isEditing: Bool
    var isDetached = false
    var masksOutput = false
    var onPopOut: (() -> Void)?

    @State private var isNamingRecipe = false
    @State private var recipeName = ""
    @FocusState private var nameFocused: Bool

    var body: some View {
        let evaluation = chain.evaluation
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.sm) {
            HStack(alignment: .top) {
                FlowLayout(spacing: GanchoTokens.Spacing.xxs) {
                    ForEach(Array(pipeline.steps.enumerated()), id: \.offset) { index, step in
                        if index > 0 {
                            Image(systemName: "arrow.right")
                                .panelFont(.caption2)
                                .foregroundStyle(.secondary)
                                .frame(height: 24)
                        }
                        stepChip(step, at: index, failed: index == evaluation.failedStepIndex)
                    }
                    addStepMenu
                }
                // Keeps the first chip's capsule clear of the scroll view's edge.
                .padding(.leading, 1)
                Spacer(minLength: 0)
                if let onPopOut {
                    Button(action: onPopOut) {
                        Image(systemName: "arrow.up.right.square")
                    }
                    .buttonStyle(.borderless)
                    .help("Pop out (⌘O)")
                    .accessibilityLabel(Text("Pop out"))
                    .accessibilityIdentifier("transform-pop-out")
                }
                Button(action: close) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help("Close")
                .accessibilityLabel(Text("Close"))
                .accessibilityIdentifier("transform-close")
            }
            HStack(alignment: .top, spacing: GanchoTokens.Spacing.xs) {
                box(Text("Before"), text: source, isResult: false)
                    .accessibilityIdentifier("transform-before")
                // A failing step keeps the output before it on screen.
                let displayedOutput =
                    masksOutput ? ClipSafePresentation.masked : evaluation.lastValidOutput
                if let index = evaluation.failedStepIndex {
                    box(
                        Text("Step \(index + 1) can’t transform this text.")
                            .foregroundStyle(GanchoTokens.Palette.warningInk),
                        text: displayedOutput, isResult: true
                    )
                    .accessibilityIdentifier("transform-after")
                } else {
                    box(
                        Text("After · will paste"), text: displayedOutput, isResult: true
                    )
                    .accessibilityIdentifier("transform-after")
                }
            }
            if isNamingRecipe {
                recipeNameRow
            } else if evaluation.failedStepIndex == nil {
                ViewThatFits(in: .horizontal) {
                    resultActions(evaluation.lastValidOutput, compact: false)
                    resultActions(evaluation.lastValidOutput, compact: true)
                }
            }
        }
        .onChange(of: nameFocused, initial: true) { _, focused in isEditing = focused }
        .onDisappear { isEditing = false }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transform-pipeline")
    }

    /// Paste, Copy and Save; short labels when the peek is too narrow for the long ones.
    private func resultActions(_ result: String, compact: Bool) -> some View {
        HStack(spacing: GanchoTokens.Spacing.xxs) {
            ActionButton(
                compact ? "Paste" : "Paste result", systemImage: "doc.on.clipboard",
                identifier: "transform-paste-result"
            ) { paste(result) }
            .help(Text(verbatim: "⇧⏎"))
            ActionButton(
                compact ? "Copy" : "Copy result", systemImage: "doc.on.doc",
                identifier: "transform-copy-result"
            ) { copy(result) }
            Spacer(minLength: 0)
            ActionButton(
                compact ? "Save" : "Save as recipe", systemImage: "square.and.arrow.down",
                identifier: "transform-save-recipe"
            ) {
                recipeName = ""
                isNamingRecipe = true
                nameFocused = true
            }
        }
    }

    private var recipeNameRow: some View {
        HStack(spacing: GanchoTokens.Spacing.xxs) {
            TextField("Recipe name", text: $recipeName)
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .onSubmit(saveNamedRecipe)
                .accessibilityIdentifier("transform-recipe-name")
            Button("Save", action: saveNamedRecipe)
                .disabled(recipeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("transform-recipe-save")
            Button("Cancel") { isNamingRecipe = false }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("transform-recipe-cancel")
        }
    }

    private func saveNamedRecipe() {
        let name = recipeName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        saveRecipe(String(name.prefix(TextRecipe.maximumNameLength)))
        isNamingRecipe = false
    }

    private func stepChip(_ step: TransformStep, at index: Int, failed: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: GanchoTokens.Radius.md)
        return HStack(spacing: 4) {
            if failed {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(GanchoTokens.Palette.warningInk)
            } else {
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(.tertiary)
            }
            Text(verbatim: title(step))
            Button {
                pipeline.remove(at: index)
                if pipeline.isEmpty { close() }
            } label: {
                Image(systemName: "xmark")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(Text("Remove step"))
            .accessibilityLabel(Text("Remove step"))
        }
        .panelFont(.caption, .medium)
        .padding(.horizontal, GanchoTokens.Spacing.xs)
        .frame(height: 24)
        .background(
            failed
                ? AnyShapeStyle(GanchoTokens.Palette.warning.opacity(0.12))
                : AnyShapeStyle(.background),
            in: shape
        )
        .overlay(
            shape.strokeBorder(
                failed ? AnyShapeStyle(GanchoTokens.Palette.warning) : AnyShapeStyle(.separator),
                lineWidth: GanchoTokens.Stroke.hairline)
        )
        .draggable(String(index))
        .dropDestination(for: String.self) { items, _ in
            guard let source = items.first.flatMap(Int.init) else { return false }
            pipeline.move(from: source, to: index)
            return true
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("transform-step-chip")
    }

    private var addStepMenu: some View {
        Menu {
            ForEach(stepSections) { section in
                Section {
                    ForEach(section.steps, id: \.self) { step in
                        Button(title(step)) { pipeline.chain(step, on: source) }
                    }
                }
            }
        } label: {
            Label("Step", systemImage: "plus")
                .panelFont(.caption, .medium)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .frame(height: 24)
        .disabled(!chain.acceptsStep)
        .accessibilityIdentifier("transform-add-step")
    }

    private func box(_ label: Text, text: String, isResult: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: GanchoTokens.Radius.md, style: .continuous)
        return VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xxs) {
            label
                .textCase(.uppercase)
                .panelFont(.caption2, .bold)
                .foregroundStyle(
                    isResult
                        ? AnyShapeStyle(GanchoTokens.Palette.ink) : AnyShapeStyle(.secondary))
            ScrollView {
                Text(verbatim: ClipTextPreview.truncated(text, limit: 8_000))
                    .panelFont(.caption, design: .monospaced)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .padding(GanchoTokens.Spacing.xs)
        .frame(
            maxWidth: .infinity, minHeight: isDetached ? 120 : 90,
            maxHeight: isDetached ? 320 : 160, alignment: .topLeading
        )
        .background(
            isResult ? AnyShapeStyle(GanchoTokens.Palette.controlFill) : AnyShapeStyle(.background),
            in: shape
        )
        .overlay(shape.strokeBorder(.separator, lineWidth: GanchoTokens.Stroke.hairline))
        // One element per box, so its identifier names the box and not each child.
        .accessibilityElement(children: .contain)
    }
}
