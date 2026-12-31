import GanchoAI
import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// Multi-finding checklist shown when a sensitive clip matches two or more
/// distinct groups, so allowing one value never silently allows the others.
struct NotSecretSelectionSheet: View {
    let pending: AppModel.PendingNotSecret
    let onConfirm: @MainActor (Set<String>) async -> ClipSecretDemotionController.Outcome
    let onCancel: () -> Void

    @State private var selectedIDs: Set<String> = []
    @State private var inlineError: LocalizedStringKey?
    @State private var isSubmitting = false

    private var isFullSelection: Bool {
        !pending.summaries.isEmpty && selectedIDs.count == pending.summaries.count
    }

    private var hasFragmentAllowableSelection: Bool {
        pending.summaries.contains {
            selectedIDs.contains($0.id) && $0.allowsFragmentException
        }
    }

    private var showsFullClipOnlyHint: Bool {
        !selectedIDs.isEmpty && !isFullSelection && !hasFragmentAllowableSelection
    }

    private var canConfirm: Bool {
        isFullSelection || hasFragmentAllowableSelection
    }

    private var fragmentAllowableIDs: Set<String> {
        Set(pending.summaries.filter(\.allowsFragmentException).map(\.id))
    }

    private var allFragmentAllowableSelected: Bool {
        fragmentAllowableIDs.isSubset(of: selectedIDs)
    }

    private var remainingCount: Int {
        if isFullSelection { return 0 }
        return pending.summaries.filter {
            !($0.allowsFragmentException && selectedIDs.contains($0.id))
        }.count
    }

    private func isRowDisabled(_ summary: ClipSecretDemotionController.FindingSummary) -> Bool {
        !summary.allowsFragmentException && !allFragmentAllowableSelected
    }

    var body: some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.md) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Choose findings that aren’t secrets")
                    .panelFont(.headline)
                Text(
                    """
                    Selected values will be ignored in other clips too. \
                    This clip stays protected until every finding is allowed.
                    """
                )
                .panelFont(.caption)
                .foregroundStyle(GanchoTokens.Palette.ink2)
                .fixedSize(horizontal: false, vertical: true)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
                    ForEach(Array(pending.summaries.enumerated()), id: \.element.id) {
                        index, summary in
                        findingRow(summary, index: index)
                    }
                }
            }
            .frame(maxHeight: 260)

            if showsFullClipOnlyHint {
                Text("Full-text-only matches require allowing all findings.")
                    .panelFont(.caption)
                    .foregroundStyle(GanchoTokens.Palette.warningInk)
                    .accessibilityIdentifier("not-secret-full-only-hint")
            } else if let inlineError {
                Text(inlineError)
                    .panelFont(.caption)
                    .foregroundStyle(GanchoTokens.Palette.danger)
                    .accessibilityIdentifier("not-secret-inline-error")
            } else if canConfirm && !isFullSelection {
                Text(
                    remainingCount == 1
                        ? LocalizedStringKey("1 finding will stay protected.")
                        : LocalizedStringKey("\(remainingCount) findings will stay protected.")
                )
                .panelFont(.caption)
                .foregroundStyle(GanchoTokens.Palette.ink2)
                .accessibilityIdentifier("not-secret-remaining-count")
            }

            HStack {
                Spacer()
                Button("Cancel") { onCancel() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("not-secret-cancel")
                Button(isFullSelection ? "Allow all" : "Allow selected") {
                    submit()
                }
                .keyboardShortcut(.defaultAction)
                .ganchoButtonStyle(.primary)
                .disabled(!canConfirm || isSubmitting)
                .accessibilityIdentifier("not-secret-confirm")
            }
            .buttonStyle(GanchoButtonStyle(.secondary))
        }
        .padding(GanchoTokens.Spacing.lg)
        .frame(width: 440)
        .onChange(of: pending.id) { _, _ in
            selectedIDs = []
            inlineError = nil
            isSubmitting = false
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("not-secret-selection-sheet")
    }

    private func toggleSelection(for summary: ClipSecretDemotionController.FindingSummary) {
        guard !isRowDisabled(summary) else { return }
        inlineError = nil
        if selectedIDs.contains(summary.id) {
            selectedIDs.remove(summary.id)
            if summary.allowsFragmentException {
                let fullOnlyIDs = Set(
                    pending.summaries.filter { !$0.allowsFragmentException }.map(\.id))
                selectedIDs.subtract(fullOnlyIDs)
            }
        } else {
            selectedIDs.insert(summary.id)
        }
    }

    private func findingRow(
        _ summary: ClipSecretDemotionController.FindingSummary, index: Int
    ) -> some View {
        let isSelected = selectedIDs.contains(summary.id)
        let isDisabled = isRowDisabled(summary)
        let shape = RoundedRectangle(cornerRadius: GanchoTokens.Radius.sm, style: .continuous)
        return Button {
            toggleSelection(for: summary)
        } label: {
            HStack(alignment: .top, spacing: GanchoTokens.Spacing.xs) {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .foregroundStyle(
                        isSelected ? GanchoTokens.Palette.ink : GanchoTokens.Palette.ink3
                    )
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(LocalizedStringKey(summary.primaryCategory.title))
                        .panelFont(.body, .medium)
                        .foregroundStyle(GanchoTokens.Palette.ink)
                    HStack(spacing: GanchoTokens.Spacing.xs) {
                        lineLabel(summary.lines)
                        if !summary.allowsFragmentException {
                            Text("Full clip only")
                                .panelFont(.caption2)
                                .foregroundStyle(GanchoTokens.Palette.ink3)
                        }
                        if summary.categories.count > 1 {
                            Text(
                                verbatim: summary.categories.dropFirst()
                                    .map { String(localized: String.LocalizationValue($0.title)) }
                                    .joined(separator: ", ")
                            )
                            .panelFont(.caption2)
                            .foregroundStyle(GanchoTokens.Palette.ink3)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(GanchoTokens.Spacing.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? GanchoTokens.Palette.controlFill : Color.clear,
                in: shape
            )
            .overlay(
                shape.strokeBorder(
                    isSelected
                        ? GanchoTokens.Palette.ink2.opacity(0.45)
                        : GanchoTokens.Palette.hairline,
                    lineWidth: GanchoTokens.Stroke.hairline))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.5 : 1)
        .help(isDisabled ? "Full-text-only matches require allowing all findings." : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("not-secret-finding-\(index)")
    }

    private func lineLabel(_ lines: [Int]) -> some View {
        let joined = lines.map(String.init).joined(separator: ", ")
        let key: LocalizedStringKey =
            lines.count == 1 ? "Line \(joined)" : "Lines \(joined)"
        return Text(key)
            .panelFont(.caption2)
            .foregroundStyle(GanchoTokens.Palette.ink2)
    }

    private func submit() {
        guard canConfirm, !isSubmitting else { return }
        isSubmitting = true
        inlineError = nil
        let chosen = selectedIDs
        Task { @MainActor in
            let outcome = await onConfirm(chosen)
            switch outcome {
            case .requiresFullClipSelection:
                isSubmitting = false
                inlineError = "Full-text-only matches require allowing all findings."
            case .keyUnavailableForPartialAllow:
                isSubmitting = false
                inlineError =
                    "Exception key is unavailable. Allow all findings or unlock Keychain."
            case .noSelection:
                isSubmitting = false
            case .demoted, .partiallyAllowed, .findingsChanged, .alreadyNotSensitive,
                .clipUnavailable, .failed:
                // Keep disabled while the sheet dismisses or reloads.
                break
            }
        }
    }
}
