import GanchoDesign
import GanchoKit
import SwiftUI

/// User choice when restoring or merging clips that would expire immediately
/// under the active retention policy.
enum RestoreProtectionChoice: String, CaseIterable, Identifiable, Sendable {
    case restoredBoard
    case keepForever
    case pin
    case restoreAnyway

    var id: String { rawValue }
}

/// Pre-restore protection sheet shared by Backup restore and Privacy Center
/// archived-store merges on macOS.
struct BackupRestoreProtectionSheet: View {
    @Environment(AppModel.self) private var model

    let inspection: GanchoArchive.RestoreInspection
    let onConfirm: @MainActor (RestoreProtectionChoice) -> Void
    let onCancel: @MainActor () -> Void

    @State private var selection: RestoreProtectionChoice = .restoredBoard
    @State private var hasResponded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            optionsList
            Divider()
            footer
        }
        .frame(width: 480)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        HStack(alignment: .top, spacing: GanchoTokens.Spacing.sm) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.title2)
                .foregroundStyle(GanchoTokens.Palette.warningInk)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Older clips would be deleted")
                    .font(.headline)
                Text(
                    "\(inspection.atRiskProtectable) clips are past your history limit or their own expiry date and would be deleted after restoring."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("restore-protection-summary")
            }
        }
        .padding(GanchoTokens.Spacing.md)
        // Keep children contained so the header identifier doesn't overwrite child AX IDs.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("restore-protection-sheet")
    }

    private var choices: [RestoreProtectionChoice] {
        RestoreProtectionChoice.allCases.filter {
            $0 != .keepForever
                || inspection.offersKeepForever(
                    tier: model.tier, syncEnabled: model.syncController.isEnabled)
        }
    }

    private var optionsList: some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
            ForEach(choices) { choice in
                optionRow(choice)
            }
        }
        .padding(GanchoTokens.Spacing.md)
    }

    private func optionRow(_ choice: RestoreProtectionChoice) -> some View {
        let isSelected = selection == choice
        return Button {
            selection = choice
        } label: {
            HStack(alignment: .top, spacing: GanchoTokens.Spacing.sm) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.body)
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .padding(.top, 1)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title(for: choice))
                        .font(.body.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                    if choice == .keepForever, inspection.atRiskByExplicitExpiry > 0 {
                        Text("Clips with their own expiry date aren’t covered.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, GanchoTokens.Spacing.sm)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: GanchoTokens.Radius.sm)
                    .fill(isSelected ? GanchoTokens.Palette.controlFill : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: GanchoTokens.Radius.sm)
                    .strokeBorder(
                        isSelected ? GanchoTokens.Palette.hairline2 : GanchoTokens.Palette.hairline,
                        lineWidth: GanchoTokens.Stroke.hairline)
            )
            .contentShape(RoundedRectangle(cornerRadius: GanchoTokens.Radius.sm))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier(for: choice))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var footer: some View {
        HStack {
            Button("Cancel") {
                guard !hasResponded else { return }
                hasResponded = true
                onCancel()
            }
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("restore-protection-cancel")
            Spacer()
            Button("Restore") {
                guard !hasResponded else { return }
                hasResponded = true
                onConfirm(selection)
            }
            .keyboardShortcut(.defaultAction)
            .ganchoButtonStyle(.primary)
            .accessibilityIdentifier("restore-protection-confirm")
        }
        .buttonStyle(GanchoButtonStyle(.secondary))
        .disabled(hasResponded)
        .padding(.horizontal, GanchoTokens.Spacing.md)
        .padding(.vertical, GanchoTokens.Spacing.sm)
    }

    private func title(for choice: RestoreProtectionChoice) -> LocalizedStringKey {
        switch choice {
        case .restoredBoard: "Put them in a “Restored” board"
        case .keepForever: "Keep history forever"
        case .pin: "Pin them"
        case .restoreAnyway: "Restore without keeping expired clips"
        }
    }

    private func identifier(for choice: RestoreProtectionChoice) -> String {
        switch choice {
        case .restoredBoard: "restore-protection-option-board"
        case .keepForever: "restore-protection-option-forever"
        case .pin: "restore-protection-option-pin"
        case .restoreAnyway: "restore-protection-option-none"
        }
    }
}
