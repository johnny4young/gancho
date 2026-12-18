import GanchoAI
import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI
import UIKit

extension ClipDetailView {
    /// The deterministic transforms fit any text-like clip and never a masked
    /// secret. Deliberately NO availability gate — they work on every device,
    /// with Apple Intelligence off.
    private var canTransform: Bool {
        isTextLike && !requiresMasking
    }

    /// Dev actions, Transform, Smart Paste and Translate as one chip group, all
    /// on device; chaining builds a step sequence over the previous valid output.
    @ViewBuilder var smartActionsSection: some View {
        let canRevealOutput = !requiresMasking || (revealed && hasLoadedFullText)
        let snapshot = canRevealOutput ? transformSession.snapshot(on: fullText) : nil
        let effectiveKind =
            snapshot.map {
                TransformCatalog.inferredKind(
                    for: $0.displayedOutput, fallbackKind: activeItem.kind)
            } ?? activeItem.kind
        let actions = canRevealOutput ? DevActions.actions(for: effectiveKind) : []
        if !actions.isEmpty || canTransform || canSmartPaste {
            Section {
                FlowLayout(spacing: 6) {
                    // The full URL, never the row's shortened preview.
                    if let linkParts, hasLoadedFullText {
                        chip("Markdown link") {
                            showActionResult(linkParts.markdownLink(title: item.title))
                        }
                        .accessibilityIdentifier("detail-markdown-link")
                    }
                    ForEach(actions) { action in
                        chip(LocalizedStringKey(action.title)) {
                            applyTransformStep(.dev(action.id))
                        }
                    }
                    if canTransform {
                        transformMenu(
                            sections: TransformCatalog.stepSections(for: effectiveKind),
                            isFull: snapshot?.isFull ?? false)
                    }
                    if canSmartPaste { smartPasteChips }
                }
                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                .listRowBackground(Color.clear)
                results(snapshot: snapshot, canRevealOutput: canRevealOutput)
            } header: {
                HStack {
                    Text("Smart actions")
                    Spacer()
                    Label("on-device", systemImage: "lock.shield")
                        .labelStyle(.titleAndIcon)
                        .textCase(nil)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func transformMenu(
        sections: [TransformCatalog.StepSection], isFull: Bool
    ) -> some View {
        Menu {
            ForEach(sections) { section in
                Section {
                    ForEach(section.steps, id: \.self) { step in
                        Button(stepTitle(step)) { applyTransformStep(step) }
                    }
                } header: {
                    sectionHeader(section.kind)
                }
            }
        } label: {
            chipLabel("Transform", systemImage: "chevron.down", trailingSymbol: true)
        }
        // A menu tints its label; this chip is a neutral one.
        .tint(.primary)
        .disabled(isFull)
        .accessibilityIdentifier("transform-menu")
    }

    @ViewBuilder
    private func sectionHeader(_ kind: TransformCatalog.StepSectionKind) -> some View {
        switch kind {
        case .suggested(let clipKind): Text(clipKind.cardName)
        case .text: Text("Text")
        case .moreDevActions: Text("More dev actions")
        }
    }

    private func stepTitle(_ step: TransformStep) -> String {
        String(localized: String.LocalizationValue(step.title))
    }

    private func applyTransformStep(_ step: TransformStep) {
        translationTask?.cancel()
        translationTask = nil
        translationRequestID = UUID()
        isThinking = false
        smartResult = nil
        actionResult = nil
        smartPasteFailed = false
        translationFailed = false
        transformSession.apply(step, on: fullText)
    }

    private func showActionResult(_ text: String) {
        transformSession.close()
        smartPasteFailed = false
        translationFailed = false
        actionResult = text
    }

    @ViewBuilder private var smartPasteChips: some View {
        ForEach(SmartPasteAction.allCases) { action in
            if action == .redactPII || model.smartPasteModelAvailable {
                Button {
                    runSmartPaste(action)
                } label: {
                    chipLabel(
                        LocalizedStringKey(action.titleKey), systemImage: "sparkles",
                        intelligent: true)
                }
                .buttonStyle(.plain)
                .disabled(isThinking)
                .accessibilityIdentifier("smart-paste-\(action.id.lowercased())-action")
            }
        }
        if !translationTargets.isEmpty {
            Menu {
                ForEach(translationTargets) { destination in
                    let code = destination.code
                    Button(LanguageName.localized(code: code)) {
                        runTranslate(to: Locale.Language(identifier: code))
                    }
                    .disabled(!destination.isAvailable)
                    .accessibilityIdentifier("translation-target-\(code)")
                }
            } label: {
                chipLabel(
                    "Translate to", systemImage: "chevron.down", trailingSymbol: true,
                    intelligent: true)
            }
            .disabled(isThinking)
            .accessibilityIdentifier("smart-paste-menu")
        }
    }

    @ViewBuilder
    private func results(
        snapshot: TransformPipelineSession.Snapshot?, canRevealOutput: Bool
    ) -> some View {
        if canSmartPaste, !translationTargets.isEmpty,
            !translationTargets.contains(where: { $0.isAvailable })
        {
            Text("Install a supported language pair or use an available on-device model.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if translationFailed { translationUnavailableMessage }
        if smartPasteFailed {
            Text("Couldn’t run that — try again.")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("smart-paste-failed-message")
        }
        if canRevealOutput, transformSession.isActive, let snapshot {
            pipelineResultSection(snapshot)
        } else if canRevealOutput, let actionResult, !actionResult.isEmpty {
            Text(actionResult).font(.body.monospaced()).textSelection(.enabled)
            Button("Copy result", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = actionResult
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        }
        if isThinking {
            Label("Thinking…", systemImage: "sparkles").foregroundStyle(.secondary)
        } else if let smartResult, !smartResult.isEmpty {
            Text(smartResult).font(.body).textSelection(.enabled)
                .accessibilityIdentifier("intelligence-result-text")
            Button("Copy result", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = smartResult
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        }
    }

    @ViewBuilder
    private func pipelineResultSection(_ snapshot: TransformPipelineSession.Snapshot) -> some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
            pipelineHeader(snapshot)
            pipelineChips(snapshot)
            if let error = snapshot.error {
                pipelineErrorBanner(error, preservedPrior: snapshot.errorPreservedPriorOutput)
            }
            if let result = snapshot.validResult {
                Text(result)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .accessibilityIdentifier("transform-after")
                Button("Copy result", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = result
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("transform-copy-result")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transform-pipeline")
    }

    private func pipelineHeader(_ snapshot: TransformPipelineSession.Snapshot) -> some View {
        HStack(spacing: GanchoTokens.Spacing.sm) {
            Group {
                if snapshot.steps.isEmpty {
                    Text("Transform")
                } else {
                    Text("Transform · \(snapshot.steps.count) steps")
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .layoutPriority(1)
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                pipelineHeaderControls(snapshot, compact: false)
                pipelineHeaderControls(snapshot, compact: true)
            }
        }
        .buttonStyle(.borderless)
    }

    private func pipelineHeaderControls(
        _ snapshot: TransformPipelineSession.Snapshot, compact: Bool
    ) -> some View {
        HStack(spacing: GanchoTokens.Spacing.sm) {
            Button {
                transformSession.stepBack()
            } label: {
                if compact {
                    Image(systemName: "arrow.uturn.backward")
                } else {
                    Label("Step back", systemImage: "arrow.uturn.backward")
                        .lineLimit(1)
                }
            }
            .font(.caption.weight(.medium))
            .disabled(!snapshot.canStepBack)
            .accessibilityLabel(Text("Step back"))
            .accessibilityIdentifier("transform-step-back")

            Button {
                transformSession.reset()
            } label: {
                if compact {
                    Image(systemName: "arrow.counterclockwise")
                } else {
                    Label("Reset", systemImage: "arrow.counterclockwise")
                        .lineLimit(1)
                }
            }
            .font(.caption.weight(.medium))
            .disabled(!snapshot.canReset)
            .accessibilityLabel(Text("Reset to original"))
            .accessibilityIdentifier("transform-reset")

            Button {
                transformSession.close()
            } label: {
                Image(systemName: "xmark")
            }
            .font(.caption.weight(.medium))
            .accessibilityLabel(Text("Close"))
            .accessibilityIdentifier("transform-close")
        }
    }

    private func pipelineChips(_ snapshot: TransformPipelineSession.Snapshot) -> some View {
        FlowLayout(spacing: 6) {
            if snapshot.steps.isEmpty {
                Text("Original")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.quaternary, in: Capsule())
                    .accessibilityIdentifier("transform-original-chip")
            } else {
                ForEach(Array(snapshot.steps.enumerated()), id: \.offset) { index, step in
                    HStack(spacing: 6) {
                        if index > 0 {
                            Image(systemName: "arrow.right")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        HStack(spacing: 4) {
                            Text(verbatim: "\(index + 1). \(stepTitle(step))")
                            Button {
                                transformSession.removeStep(at: index)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2)
                                    .padding(4)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("Remove step"))
                        }
                        .font(.caption.weight(.medium))
                        .padding(.leading, 8)
                        .padding(.trailing, 4)
                        .padding(.vertical, 4)
                        .background(.quaternary, in: Capsule())
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel(Text(verbatim: "\(index + 1). \(stepTitle(step))"))
                        .accessibilityIdentifier("transform-step-chip")
                    }
                }
            }
        }
    }

    private func pipelineErrorBanner(
        _ error: TransformPipelineSession.ErrorReason, preservedPrior: Bool
    ) -> some View {
        let isDismissible: Bool =
            switch error {
            case .stepFailed, .pipelineFull: true
            case .existingStepFailed: false
            }
        return HStack(spacing: GanchoTokens.Spacing.xs) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .accessibilityHidden(true)
            pipelineErrorMessage(error, preservedPrior: preservedPrior)
                .font(.caption)
            Spacer(minLength: 0)
            if isDismissible {
                Button {
                    transformSession.clearError()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("Dismiss"))
                .accessibilityIdentifier("transform-error-dismiss")
            }
        }
        .foregroundStyle(ReadableInk(base: GanchoTokens.Palette.danger, onWash: 0.10))
        .padding(.horizontal, GanchoTokens.Spacing.xs)
        .padding(.vertical, GanchoTokens.Spacing.xxs + 2)
        .background(
            GanchoTokens.Palette.danger.opacity(0.10),
            in: RoundedRectangle(cornerRadius: GanchoTokens.Radius.md, style: .continuous)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transform-error")
    }

    @ViewBuilder
    private func pipelineErrorMessage(
        _ error: TransformPipelineSession.ErrorReason, preservedPrior: Bool
    ) -> some View {
        switch error {
        case .stepFailed(let step):
            let name = stepTitle(step)
            if preservedPrior {
                Text("\(name) can’t transform this output. Previous result kept.")
            } else {
                Text("\(name) can’t transform this text.")
            }
        case .existingStepFailed(let index, let step):
            let name = stepTitle(step)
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

    private func chip(_ title: LocalizedStringKey, _ run: @escaping () -> Void) -> some View {
        Button(action: run) { chipLabel(title, systemImage: nil) }
            .buttonStyle(.plain)
    }

    /// A quiet chip for deterministic actions; the selection wash for intelligence.
    private func chipLabel(
        _ title: LocalizedStringKey, systemImage: String?, trailingSymbol: Bool = false,
        intelligent: Bool = false
    ) -> some View {
        HStack(spacing: 4) {
            if let systemImage, !trailingSymbol {
                Image(systemName: systemImage).font(.caption2)
            }
            Text(title)
            if let systemImage, trailingSymbol {
                Image(systemName: systemImage).font(.caption2)
            }
        }
        .font(.subheadline)
        .padding(.horizontal, GanchoTokens.Spacing.sm)
        .frame(minHeight: 30)
        .foregroundStyle(
            intelligent ? AnyShapeStyle(GanchoTokens.Palette.ink) : AnyShapeStyle(.primary)
        )
        .background(
            intelligent
                ? AnyShapeStyle(GanchoTokens.Palette.selectionWash) : AnyShapeStyle(.quaternary),
            in: Capsule()
        )
        .contentShape(Capsule())
    }
}
