import GanchoDesign
import GanchoKit
import SwiftUI

/// User choice when restoring clips that would expire under the active
/// retention policy on iOS.
enum IOSRestoreProtectionChoice: String, CaseIterable, Identifiable, Sendable {
    case restoredBoard
    case keepForever
    case pin
    case restoreAnyway

    var id: String { rawValue }
}

/// Pre-restore protection sheet for iOS Settings backup restore.
struct IOSBackupRestoreProtectionSheet: View {
    let inspection: GanchoArchive.RestoreInspection
    let onConfirm: @MainActor (IOSRestoreProtectionChoice) -> Void
    let onCancel: @MainActor () -> Void

    @State private var selection: IOSRestoreProtectionChoice = .restoredBoard

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(alignment: .top, spacing: GanchoTokens.Spacing.sm) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.title3)
                            .foregroundStyle(GanchoTokens.Palette.warningInk)
                            .accessibilityHidden(true)
                        Text(
                            "\(inspection.atRiskProtectable) clips are older than your history limit and would be deleted after restoring."
                        )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    }
                }
                Section {
                    ForEach(IOSRestoreProtectionChoice.allCases) { choice in
                        optionRow(choice)
                    }
                }
            }
            .navigationTitle(Text("Older clips would be deleted"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { onCancel() }
                        .accessibilityIdentifier("restore-protection-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Restore") { onConfirm(selection) }
                        .accessibilityIdentifier("restore-protection-confirm")
                }
            }
        }
    }

    private func optionRow(_ choice: IOSRestoreProtectionChoice) -> some View {
        let isSelected = selection == choice
        return Button {
            selection = choice
        } label: {
            HStack(alignment: .top, spacing: GanchoTokens.Spacing.sm) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title(for: choice))
                        .font(.body.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                    Text(detail(for: choice))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityIdentifier(identifier(for: choice))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private func title(for choice: IOSRestoreProtectionChoice) -> LocalizedStringKey {
        switch choice {
        case .restoredBoard: "Put them in a “Restored” board"
        case .keepForever: "Keep history forever"
        case .pin: "Pin them"
        case .restoreAnyway: "Restore without keeping expired clips"
        }
    }

    private func detail(for choice: IOSRestoreProtectionChoice) -> LocalizedStringKey {
        switch choice {
        case .restoredBoard:
            "Keeps them safe without changing your history limit."
        case .keepForever:
            if inspection.atRiskByExplicitExpiry > 0 {
                """
                Saves this setting on this device so history stops expiring \
                automatically. Clips with their own expiry date aren’t covered.
                """
            } else {
                "Saves this setting on this device so history stops expiring automatically."
            }
        case .pin:
            "Pins each older clip so it never expires."
        case .restoreAnyway:
            "Restores as-is; expired clips will be cleaned up automatically."
        }
    }

    private func identifier(for choice: IOSRestoreProtectionChoice) -> String {
        switch choice {
        case .restoredBoard: "restore-protection-option-board"
        case .keepForever: "restore-protection-option-forever"
        case .pin: "restore-protection-option-pin"
        case .restoreAnyway: "restore-protection-option-none"
        }
    }
}
