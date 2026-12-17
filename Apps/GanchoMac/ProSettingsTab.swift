import GanchoDesign
import GanchoKit
import SwiftUI

struct ProSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var clipCount: Int?
    @FocusState private var isMigrationFieldFocused: Bool
    #if GANCHO_DIRECT_DOWNLOAD
        /// Result of the last deactivation, so a Polar outage is
        /// reported rather than swallowed — the slot may still be held.
        @State private var deactivationNote: LicenseNote?
        /// Names the slot to free in the account when it couldn't be released.
        @State private var releasedInstanceName: String?
        @State private var isMigratingLicense = false
        @State private var isSubmittingMigration = false
        @State private var migrationKey = ""
        @State private var migrationNote: LicenseNote?

        /// Uses `LocalizedStringKey` for app copy so live language switches
        /// update on screen, and `Text(verbatim:)` for raw OS error messages.
        private enum LicenseNote: Equatable {
            case slotNotReleased
            case migrationSucceeded
            case migrationOffline
            case migrationRejected
            case migrationNotSaved
            case systemError(String)

            @ViewBuilder var textView: some View {
                switch self {
                case .slotNotReleased:
                    Text(
                        "Removed from this Mac, but the Polar slot couldn’t be released. Free it in your account."
                    )
                case .migrationSucceeded:
                    Text("License migrated to this Mac.")
                case .migrationOffline:
                    Text(
                        "Could not reach the licensing service. Your current Pro license stays active."
                    )
                case .migrationRejected:
                    Text("That license key was rejected. Your current Pro license stays active.")
                case .migrationNotSaved:
                    Text(
                        // swiftlint:disable:next line_length
                        "Your key is valid, but the license couldn’t be saved on this Mac. Check Keychain access and try again."
                    )
                case .systemError(let message):
                    Text(verbatim: message)
                }
            }
        }
    #endif

    var body: some View {
        Form {
            LabeledContent("Plan") {
                if model.tier == .pro {
                    Text("Pro")
                } else {
                    Text("Free")
                }
            }
            .accessibilityIdentifier("pro-plan-row")
            if let clipCount {
                LabeledContent("Clips kept for you", value: clipCount.formatted())
                    .accessibilityIdentifier("pro-clips-kept")
            }
            if model.tier != .pro {
                Button("See what Pro adds") {
                    model.paywallWindow.show(trigger: .settingsPro, model: model)
                }
                .accessibilityIdentifier("pro-see-what-pro-adds")
            }
            Text(
                "Pro unlocks unlimited history, pins, boards, and encrypted iCloud sync across your devices."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
            #if GANCHO_DIRECT_DOWNLOAD
                // Polar counts one activation per Mac, so moving a
                // license needs an explicit way to release this one. Without
                // it a user replacing their Mac would silently run out of
                // activations with no way to reclaim them from the app.
                if model.tier == .pro {
                    SettingsSection("License") {
                        if let instanceName = model.licenseInstanceName {
                            LabeledContent("This Mac", value: instanceName)
                                .accessibilityIdentifier("license-instance-name")
                        }
                        if model.needsLicenseMigration {
                            migrationControls
                        }
                        if let migrationNote {
                            migrationNote.textView
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        // A previous provider's slot can't be released from here,
                        // and its key can't be activated again.
                        if !model.needsLicenseMigration {
                            Button("Deactivate this Mac") {
                                Task { await deactivate() }
                            }
                            .accessibilityIdentifier("deactivate-license")
                            Text(
                                "Frees this activation so the license can move to another Mac. Your history stays here."
                            )
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        }
                    }
                } else if let deactivationNote {
                    // Deactivating already dropped Pro, so the License section is gone.
                    if let releasedInstanceName {
                        LabeledContent("This Mac", value: releasedInstanceName)
                    }
                    deactivationNote.textView
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("deactivation-note")
                }
                SettingsSection("Software Updates") {
                    Button("Check for Updates…") { model.updater.checkForUpdates() }
                        .accessibilityIdentifier("pro-check-updates")
                    Text(
                        "Direct downloads update themselves automatically; you can also check now."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            #endif
            #if DEBUG
                Section {
                    Button {
                        model.resetSyncAndRepull()
                    } label: {
                        Text(verbatim: "Reset & re-pull sync")
                    }
                    .accessibilityIdentifier("debug-reset-sync")
                } header: {
                    Text(verbatim: "Debug")
                }
            #endif
        }
        .formStyle(.grouped)
        .padding(GanchoTokens.Spacing.md)
        .task {
            // "Kept for you" = everything on disk: the visible clips PLUS the
            // archived ones free-tier enforcement hides but never deletes (the
            // upgrade carrot). Pro releases all archives, so there the archived
            // term is 0 and this equals the visible count.
            guard let store = model.fullStore, let visible = try? await store.count() else {
                return
            }
            let archived = (try? await store.archivedCount()) ?? 0
            clipCount = visible + archived
        }
    }

    #if GANCHO_DIRECT_DOWNLOAD
        @ViewBuilder
        private var migrationControls: some View {
            if isMigratingLicense {
                HStack(spacing: GanchoTokens.Spacing.xs) {
                    TextField("New license key", text: $migrationKey)
                        .textFieldStyle(.roundedBorder)
                        .focused($isMigrationFieldFocused)
                        .disabled(isSubmittingMigration)
                        .accessibilityIdentifier("migrate-license-key-field")
                    Button("Activate new key") {
                        Task { await submitMigration() }
                    }
                    .disabled(
                        isSubmittingMigration
                            || migrationKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                    .accessibilityIdentifier("migrate-license-submit")
                    Button("Cancel") {
                        migrationKey = ""
                        isMigratingLicense = false
                    }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSubmittingMigration)
                    .accessibilityIdentifier("migrate-license-cancel")
                }
            } else {
                Button("Migrate license") {
                    isMigratingLicense = true
                    migrationNote = nil
                    Task { @MainActor in
                        await Task.yield()
                        guard isMigratingLicense else { return }
                        isMigrationFieldFocused = true
                    }
                }
                .accessibilityIdentifier("migrate-license")
            }
        }

        private func submitMigration() async {
            guard !isSubmittingMigration else { return }
            let trimmed = migrationKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            isSubmittingMigration = true
            defer { isSubmittingMigration = false }
            switch await model.activateLicense(trimmed) {
            case .activated:
                migrationKey = ""
                isMigratingLicense = false
                migrationNote = .migrationSucceeded
            case .invalidKey, .notLicensable:
                migrationNote = .migrationRejected
            case .networkUnavailable:
                migrationNote = .migrationOffline
            case .storageUnavailable:
                migrationNote = .migrationNotSaved
            }
        }

        /// Releases the Polar slot. The local license is dropped either
        /// way — the user asked to sign out here — so an outage is reported as
        /// a note, not as a failure that leaves them stuck.
        private func deactivate() async {
            migrationNote = nil
            releasedInstanceName = model.licenseInstanceName
            switch await model.deactivateLicense() {
            case .networkUnavailable:
                deactivationNote = .slotNotReleased
            case .storageUnavailable(let reason):
                // System error text: already localized by the OS, shown as-is.
                deactivationNote = .systemError(reason)
            default:
                deactivationNote = nil
            }
        }
    #endif

}
