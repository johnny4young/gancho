import GanchoAI
import GanchoAppCore
import GanchoDesign
import GanchoKit
import SwiftUI

/// Multi-finding checklist presented on iOS when a sensitive clip matches two
/// or more distinct groups, keeping unchecked values protected.
struct NotSecretSelectionSheet: View {
    let pending: IOSAppModel.PendingNotSecret
    let onConfirm: @MainActor (Set<String>) async -> IOSAppModel.NotSecretResult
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
        NavigationStack {
            List {
                Section {
                    Text(
                        """
                        Selected values will be ignored in other clips too. \
                        This clip stays protected until every finding is allowed.
                        """
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
                }

                Section {
                    ForEach(Array(pending.summaries.enumerated()), id: \.element.id) {
                        index, summary in
                        findingRow(summary, index: index)
                    }
                }

                if showsFullClipOnlyHint {
                    Section {
                        Text("Full-text-only matches require allowing all findings.")
                            .font(.footnote)
                            .foregroundStyle(GanchoTokens.Palette.warningInk)
                            .accessibilityIdentifier("detail-not-secret-full-only-hint")
                    }
                } else if let inlineError {
                    Section {
                        Text(inlineError)
                            .font(.footnote)
                            .foregroundStyle(GanchoTokens.Palette.danger)
                            .accessibilityIdentifier("detail-not-secret-inline-error")
                    }
                } else if canConfirm && !isFullSelection {
                    Section {
                        Text(
                            remainingCount == 1
                                ? LocalizedStringKey("1 finding will stay protected.")
                                : LocalizedStringKey(
                                    "\(remainingCount) findings will stay protected.")
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("detail-not-secret-remaining-count")
                    }
                }
            }
            .navigationTitle("Choose findings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                        .accessibilityIdentifier("detail-not-secret-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isFullSelection ? "Allow all" : "Allow selected") {
                        submit()
                    }
                    .disabled(!canConfirm || isSubmitting)
                    .accessibilityIdentifier("detail-not-secret-confirm")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onChange(of: pending.id) { _, _ in
            selectedIDs = []
            inlineError = nil
            isSubmitting = false
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("detail-not-secret-sheet")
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
        return Button {
            toggleSelection(for: summary)
        } label: {
            HStack(alignment: .top, spacing: GanchoTokens.Spacing.sm) {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .foregroundStyle(
                        isSelected ? GanchoTokens.Palette.ink : GanchoTokens.Palette.ink3
                    )
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(LocalizedStringKey(summary.primaryCategory.title))
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                    HStack(spacing: GanchoTokens.Spacing.xs) {
                        lineLabel(summary.lines)
                        if !summary.allowsFragmentException {
                            Text("Full clip only")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if summary.categories.count > 1 {
                            Text(
                                verbatim: summary.categories.dropFirst()
                                    .map { String(localized: String.LocalizationValue($0.title)) }
                                    .joined(separator: ", ")
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.5 : 1)
        .accessibilityHint(
            isDisabled
                ? Text("Full-text-only matches require allowing all findings.")
                : Text(verbatim: "")
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("detail-not-secret-finding-\(index)")
    }

    private func lineLabel(_ lines: [Int]) -> some View {
        let joined = lines.map(String.init).joined(separator: ", ")
        let key: LocalizedStringKey =
            lines.count == 1 ? "Line \(joined)" : "Lines \(joined)"
        return Text(key)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func submit() {
        guard canConfirm, !isSubmitting else { return }
        isSubmitting = true
        inlineError = nil
        let chosen = selectedIDs
        Task { @MainActor in
            let result = await onConfirm(chosen)
            switch result {
            case .requiresFullClipSelection:
                isSubmitting = false
                inlineError = "Full-text-only matches require allowing all findings."
            case .keyUnavailableForPartialAllow:
                isSubmitting = false
                inlineError =
                    "Exception key is unavailable. Allow all findings or unlock Keychain."
            case .noSelection:
                isSubmitting = false
            case .demoted, .partiallyAllowed, .findingsChanged, .unavailable, .failed:
                // Keep disabled while the sheet dismisses or reloads.
                break
            }
        }
    }
}
