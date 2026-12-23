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
    let inspection: GanchoArchive.RestoreInspection
    let onConfirm: @MainActor (RestoreProtectionChoice) -> Void
    let onCancel: @MainActor () -> Void

    @State private var selection: RestoreProtectionChoice = .restoredBoard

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
                    "\(inspection.atRiskProtectable) clips are older than your history limit and would be deleted after restoring."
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

    private var optionsList: some View {
        VStack(alignment: .leading, spacing: GanchoTokens.Spacing.xs) {
            ForEach(RestoreProtectionChoice.allCases) { choice in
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
                    Text(detail(for: choice))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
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
            Button("Cancel") { onCancel() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("restore-protection-cancel")
            Spacer()
            Button("Restore") { onConfirm(selection) }
                .keyboardShortcut(.defaultAction)
                .ganchoButtonStyle(.primary)
                .accessibilityIdentifier("restore-protection-confirm")
        }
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

    private func detail(for choice: RestoreProtectionChoice) -> LocalizedStringKey {
        switch choice {
        case .restoredBoard:
            "Keeps them safe without changing your history limit."
        case .keepForever:
            if inspection.atRiskByExplicitExpiry > 0 {
                "Turns off automatic history expiry. Clips with their own expiry date aren’t covered."
            } else {
                "Turns off automatic history expiry for all clips."
            }
        case .pin:
            "Pins each older clip so it never expires."
        case .restoreAnyway:
            "Restores as-is; expired clips will be cleaned up automatically."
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
