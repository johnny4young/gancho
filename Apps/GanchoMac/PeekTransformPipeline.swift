import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// The Transform pipeline: active step chain (drag to reorder, × to remove,
/// + Step to chain, Step back / Reset), inline error feedback, and before / after.
struct PeekTransformPipeline: View {
    @Binding var session: TransformPipelineSession
    let source: String
    let clipKind: ClipContentKind
    let title: (TransformStep) -> String
    let applyStep: (TransformStep) -> Void
    let paste: (String) -> Void
    let copy: (String) -> Void
    let saveRecipe: (String) -> Void
    let close: () -> Void
    @Binding var isEditing: Bool

    @State private var isNamingRecipe = false
    @State private var recipeName = ""
    @FocusState private var nameFocused: Bool

    var body: some View {
        let snapshot = session.snapshot(on: source)
        let effectiveKind = TransformCatalog.inferredKind(
            for: snapshot.displayedOutput, fallbackKind: clipKind)
        let sections = TransformCatalog.stepSections(for: effectiveKind)

        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.sm) {
            headerBar(snapshot)
            stepStrip(snapshot: snapshot, sections: sections)
            if let error = snapshot.error {
                errorBanner(error, preservedPrior: snapshot.errorPreservedPriorOutput)
            }
            comparisonBoxes(snapshot)
            if isNamingRecipe {
                recipeNameRow
            } else if let result = snapshot.validResult {
                ViewThatFits(in: .horizontal) {
                    resultActions(result, compact: false)
                    resultActions(result, compact: true)
                }
            }
        }
        .onChange(of: nameFocused, initial: true) { _, focused in isEditing = focused }
        .onChange(of: isNamingRecipe) { _, naming in
            if !naming {
                nameFocused = false
                isEditing = false
            }
        }
        .onChange(of: snapshot.validResult == nil) { _, empty in
            if empty { isNamingRecipe = false }
        }
        .onDisappear { isEditing = false }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transform-pipeline")
    }

    private func headerBar(_ snapshot: TransformPipelineSession.Snapshot) -> some View {
        HStack(spacing: GanchoTokens.Spacing.xs) {
            headerLabel(stepCount: snapshot.steps.count)
                .foregroundStyle(GanchoTokens.Palette.ink2)
                .layoutPriority(1)
                .accessibilityIdentifier("transform-header")
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                headerControls(snapshot, compact: false)
                headerControls(snapshot, compact: true)
            }
        }
    }

    @ViewBuilder
    private func headerLabel(stepCount: Int) -> some View {
        if stepCount == 0 {
            Text("Transform").panelFont(.caption, .semibold).lineLimit(1)
        } else {
            Text("Transform · \(stepCount) steps").panelFont(.caption, .semibold).lineLimit(1)
        }
    }

    private func headerControls(
        _ snapshot: TransformPipelineSession.Snapshot, compact: Bool
    ) -> some View {
        HStack(spacing: GanchoTokens.Spacing.xs) {
            Button {
                isNamingRecipe = false
                session.stepBack()
            } label: {
                if compact {
                    Image(systemName: "arrow.uturn.backward")
                } else {
                    Label("Step back", systemImage: "arrow.uturn.backward")
                        .labelStyle(.titleAndIcon)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.borderless)
            .panelFont(.caption, .medium)
            .foregroundStyle(
                snapshot.canStepBack ? GanchoTokens.Palette.ink2 : GanchoTokens.Palette.ink3
            )
            .disabled(!snapshot.canStepBack)
            .help("Step back")
            .accessibilityLabel(Text("Step back"))
            .accessibilityIdentifier("transform-step-back")

            Button {
                isNamingRecipe = false
                session.reset()
            } label: {
                if compact {
                    Image(systemName: "arrow.counterclockwise")
                } else {
                    Label("Reset", systemImage: "arrow.counterclockwise")
                        .labelStyle(.titleAndIcon)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.borderless)
            .panelFont(.caption, .medium)
            .foregroundStyle(
                snapshot.canReset ? GanchoTokens.Palette.ink2 : GanchoTokens.Palette.ink3
            )
            .disabled(!snapshot.canReset)
            .help("Reset to original")
            .accessibilityLabel(Text("Reset to original"))
            .accessibilityIdentifier("transform-reset")

            Button(action: close) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("Close")
            .accessibilityLabel(Text("Close"))
            .accessibilityIdentifier("transform-close")
        }
    }

    private func stepStrip(
        snapshot: TransformPipelineSession.Snapshot, sections: [TransformCatalog.StepSection]
    ) -> some View {
        FlowLayout(spacing: GanchoTokens.Spacing.xxs) {
            if snapshot.steps.isEmpty {
                Text("Original")
                    .panelFont(.caption, .medium)
                    .foregroundStyle(GanchoTokens.Palette.ink2)
                    .padding(.horizontal, GanchoTokens.Spacing.xs)
                    .frame(height: 24)
                    .background(
                        GanchoTokens.Palette.controlFill,
                        in: RoundedRectangle(cornerRadius: GanchoTokens.Radius.md)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: GanchoTokens.Radius.md)
                            .strokeBorder(.separator, lineWidth: GanchoTokens.Stroke.hairline)
                    )
                    .accessibilityIdentifier("transform-original-chip")
            } else {
                ForEach(Array(snapshot.steps.enumerated()), id: \.offset) { index, step in
                    if index > 0 {
                        Image(systemName: "arrow.right")
                            .panelFont(.caption2)
                            .foregroundStyle(.secondary)
                            .frame(height: 24)
                    }
                    stepChip(step, at: index, isFailed: isFailed(at: index, snapshot: snapshot))
                }
            }
            addStepMenu(sections: sections, isFull: snapshot.isFull)
        }
        // Keeps the first chip's capsule clear of the scroll view's edge.
        .padding(.leading, 1)
    }

    private func isFailed(at index: Int, snapshot: TransformPipelineSession.Snapshot) -> Bool {
        guard case .existingStepFailed(let failedIndex, _) = snapshot.error else { return false }
        return failedIndex == index
    }

    private func errorBanner(
        _ error: TransformPipelineSession.ErrorReason, preservedPrior: Bool
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: GanchoTokens.Radius.md, style: .continuous)
        let isDismissible: Bool =
            switch error {
            case .stepFailed, .pipelineFull: true
            case .existingStepFailed: false
            }
        return HStack(spacing: GanchoTokens.Spacing.xs) {
            Image(systemName: "exclamationmark.triangle.fill")
                .panelFont(.caption)
                .accessibilityHidden(true)
            errorMessage(error, preservedPrior: preservedPrior)
                .panelFont(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if isDismissible {
                Button {
                    session.clearError()
                } label: {
                    Image(systemName: "xmark")
                        .panelFont(.caption2)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("Dismiss"))
                .accessibilityIdentifier("transform-error-dismiss")
            }
        }
        .foregroundStyle(ReadableInk(base: GanchoTokens.Palette.danger, onWash: 0.10))
        .padding(.horizontal, GanchoTokens.Spacing.xs)
        .padding(.vertical, GanchoTokens.Spacing.xxs + 2)
        .background(GanchoTokens.Palette.danger.opacity(0.10), in: shape)
        .overlay(
            shape.strokeBorder(
                GanchoTokens.Palette.danger.opacity(0.25), lineWidth: GanchoTokens.Stroke.hairline)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transform-error")
    }

    @ViewBuilder
    private func errorMessage(
        _ error: TransformPipelineSession.ErrorReason, preservedPrior: Bool
    ) -> some View {
        switch error {
        case .stepFailed(let step):
            let name = title(step)
            if preservedPrior {
                Text("\(name) can’t transform this output. Previous result kept.")
            } else {
                Text("\(name) can’t transform this text.")
            }
        case .existingStepFailed(let index, let step):
            let name = title(step)
            if preservedPrior {
                Text(
                    "Step \(index + 1) (\(name)) can’t transform this output. Previous result kept."
                )
            } else {
                Text("Step \(index + 1) (\(name)) can’t transform this text.")
            }
        case .pipelineFull:
            Text("Up to \(TransformPipeline.maximumSteps) steps can be chained at once.")
        }
    }

    private func comparisonBoxes(_ snapshot: TransformPipelineSession.Snapshot) -> some View {
        let afterLabel: Text =
            if snapshot.validResult != nil {
                Text("After · will paste")
            } else if snapshot.steps.isEmpty {
                Text("After · original")
            } else {
                Text("After · previous step")
            }
        return HStack(alignment: .top, spacing: GanchoTokens.Spacing.xs) {
            box(Text("Before"), text: source, isResult: false, identifier: "transform-before")
            box(
                afterLabel, text: snapshot.displayedOutput, isResult: snapshot.validResult != nil,
                identifier: "transform-after")
        }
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
                .accessibilityIdentifier("transform-recipe-cancel")
        }
    }

    private func saveNamedRecipe() {
        let name = recipeName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        saveRecipe(String(name.prefix(TextRecipe.maximumNameLength)))
        isNamingRecipe = false
    }

    private func stepChip(_ step: TransformStep, at index: Int, isFailed: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text(verbatim: "\(index + 1).")
                .foregroundStyle(GanchoTokens.Palette.ink3)
            Text(verbatim: title(step))
            Button {
                isNamingRecipe = false
                session.removeStep(at: index)
            } label: {
                Image(systemName: "xmark")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Remove step"))
            .accessibilityIdentifier("transform-remove-step")
        }
        .panelFont(.caption, .medium)
        .padding(.horizontal, GanchoTokens.Spacing.xs)
        .frame(height: 24)
        .background(.background, in: .rect(cornerRadius: GanchoTokens.Radius.md))
        .overlay(
            RoundedRectangle(cornerRadius: GanchoTokens.Radius.md)
                .strokeBorder(
                    isFailed
                        ? AnyShapeStyle(GanchoTokens.Palette.danger) : AnyShapeStyle(.separator),
                    lineWidth: GanchoTokens.Stroke.hairline)
        )
        .draggable(String(index))
        .dropDestination(for: String.self) { items, _ in
            guard let source = items.first.flatMap(Int.init),
                session.pipeline.steps.indices.contains(source)
            else { return false }
            isNamingRecipe = false
            session.moveStep(from: source, to: index)
            return true
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "\(index + 1). \(title(step))"))
        .accessibilityIdentifier("transform-step-chip")
    }

    private func addStepMenu(
        sections: [TransformCatalog.StepSection], isFull: Bool
    ) -> some View {
        Menu {
            ForEach(sections) { section in
                Section {
                    ForEach(section.steps, id: \.self) { step in
                        Button(title(step)) { applyStep(step) }
                    }
                } header: {
                    sectionHeader(section.kind)
                }
            }
        } label: {
            Label("Step", systemImage: "plus")
                .panelFont(.caption, .medium)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .frame(height: 24)
        .disabled(isFull)
        .accessibilityIdentifier("transform-add-step")
    }

    @ViewBuilder
    private func sectionHeader(_ kind: TransformCatalog.StepSectionKind) -> some View {
        switch kind {
        case .suggested(let clipKind): Text(clipKind.cardName)
        case .text: Text("Text")
        case .moreDevActions: Text("More dev actions")
        }
    }

    private func box(
        _ label: Text, text: String, isResult: Bool, identifier: String
    ) -> some View {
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
        .frame(maxWidth: .infinity, minHeight: 90, maxHeight: 160, alignment: .topLeading)
        .background(
            isResult ? AnyShapeStyle(GanchoTokens.Palette.controlFill) : AnyShapeStyle(.background),
            in: shape
        )
        .overlay(shape.strokeBorder(.separator, lineWidth: GanchoTokens.Stroke.hairline))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }
}
