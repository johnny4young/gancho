import GanchoDesign
import GanchoKit
import SwiftUI

extension PrivacyCenterView {
    /// The proofs first: encryption with a Verify that runs on this Mac, sync,
    /// the last content read, agent access and the network boundary.
    var verifySection: some View {
        Section("Verify, don’t trust") {
            verifyRow(symbol: "lock", tint: GanchoTokens.Palette.ink2) {
                Text("History is encrypted on this Mac")
                Text(
                    "SQLCipher database, sealed image and file blobs. The key lives in your login Keychain."
                )
                if let verification { verificationResult(verification) }
            } action: {
                Button("Verify") {
                    verifying = true
                    Task {
                        verification = await model.verifyEncryption()
                        verifying = false
                    }
                }
                .disabled(verifying || model.storageIsEphemeral || model.fullStore == nil)
                .accessibilityIdentifier("privacy-verify-encryption")
            }
            verifyRow(symbol: "checkmark.icloud", tint: GanchoTokens.Palette.ink2) {
                Text("iCloud sync")
                if case .idle = model.syncStatus {
                    Text("Off · your private iCloud database, with Pro")
                } else {
                    SyncStatusView(status: model.syncStatus, showsSuggestion: true)
                }
            } action: {
                Button("Force sync") { model.forceSync() }
                    .accessibilityIdentifier("force-sync")
            }
            verifyRow(symbol: "eye", tint: Color.secondary) {
                Text("Last content read")
                if let date = model.monitor.lastContentReadAt {
                    Text("\(Text(date, style: .relative)) ago")
                } else {
                    Text("Never")
                }
            } action: {
                EmptyView()
            }
            verifyRow(symbol: "puzzlepiece", tint: Color.secondary) {
                Text("Local AI agents (MCP)")
                Text(
                    model.mcpConfig.isEnabled
                        ? "On · \(mcpCalls) calls this week · \(mcpDenied) denied"
                        : "Off · \(mcpCalls) calls this week · \(mcpDenied) denied")
            } action: {
                Button("MCP Access…") { model.mcpAccessWindow.show(model: model) }
                    .accessibilityIdentifier("open-mcp-access")
            }
            verifyRow(symbol: "network", tint: Color.secondary) {
                Text("Network")
                Text(
                    // swiftlint:disable:next line_length
                    "Gancho never sends clipboard content to analytics. Optional iCloud sync uses your private iCloud account; verify the boundary with Little Snitch or any network monitor."
                )
            } action: {
                EmptyView()
            }
        }
    }

    private func verifyRow<Details: View, Action: View>(
        symbol: String, tint: some ShapeStyle, @ViewBuilder details: () -> Details,
        @ViewBuilder action: () -> Action
    ) -> some View {
        LabeledContent {
            action()
        } label: {
            Label {
                details()
            } icon: {
                Image(systemName: symbol).foregroundStyle(tint)
            }
        }
    }

    /// What Verify found, in the row: a pass names the cipher, a miss names what failed.
    private func verificationResult(_ report: StoreEncryptionReport) -> some View {
        Group {
            if report.isVerified, let version = report.cipherVersion {
                Text("Verified · SQLCipher \(version) · unreadable without its key")
                    .foregroundStyle(GanchoTokens.Palette.ink2)
            } else if !report.fileFound {
                Text("There’s no database file on this Mac to check.")
                    .foregroundStyle(GanchoTokens.Palette.danger)
            } else if !report.opensWithKey {
                Text("Couldn’t open the database with its key.")
                    .foregroundStyle(GanchoTokens.Palette.danger)
            } else {
                Text("The database file isn’t encrypted.")
                    .foregroundStyle(GanchoTokens.Palette.danger)
            }
        }
        .accessibilityIdentifier("privacy-verify-result")
    }

    var archivedHistoryRecoveryCard: some View {
        archiveCardContent
            .alert("Delete archived copies?", isPresented: $confirmsArchivedCopiesDeletion) {
                Button("Delete", role: .destructive) {
                    runArchiveRestoreAction { await model.deleteArchivedCopies() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(
                    // swiftlint:disable:next line_length
                    "Archived and replaced histories on this Mac are permanently deleted and can’t be restored. Your current history stays."
                )
            }
    }

    @ViewBuilder
    private var archiveCardContent: some View {
        if model.interruptedArchiveRestore {
            archiveRecoveryCard(
                title: Text("Couldn’t finish restoring"),
                detail: nil,
                action: HStack(spacing: GanchoTokens.Spacing.xs) {
                    Button("Undo restore") {
                        runArchiveRestoreAction {
                            if await model.undoInterruptedArchiveRestore() {
                                model.relaunchAfterArchiveRestore()
                            }
                        }
                    }
                    .accessibilityIdentifier("privacy-restore-undo")
                    // A transient failure, such as a busy lease, finishes on relaunch.
                    Button("Relaunch") { model.relaunchAfterArchiveRestore() }
                        .accessibilityIdentifier("privacy-relaunch-archive-restore")
                }
                .disabled(model.archiveActionInFlight)
            )
            .accessibilityIdentifier("privacy-archive-restore-interrupted")
        } else if model.pendingArchiveRestore {
            archiveRecoveryCard(
                title: Text("Archived history restore scheduled"),
                detail: Text("Restart Gancho to finish restoring your archived clips."),
                action: HStack(spacing: GanchoTokens.Spacing.xs) {
                    Button("Cancel restore") {
                        runArchiveRestoreAction { await model.cancelScheduledArchiveRestore() }
                    }
                    .accessibilityIdentifier("privacy-restore-cancel")
                    Button("Relaunch") { model.relaunchAfterArchiveRestore() }
                        .accessibilityIdentifier("privacy-relaunch-archive-restore")
                }
                .disabled(model.archiveActionInFlight)
            )
            .accessibilityIdentifier("privacy-archive-restore-scheduled")
        } else if let archive = model.recoverableArchives.first {
            archiveRecoveryCard(
                title: Text("Archived history found"),
                detail: Text("\(archive.clipCount) clips in a preserved store can be restored."),
                action: HStack(spacing: GanchoTokens.Spacing.xs) {
                    deleteArchivedCopiesButton
                    Button("Restore…") { pendingArchiveToRestore = archive }
                        .disabled(model.archiveActionInFlight)
                        .accessibilityIdentifier("privacy-restore-archive-button")
                }
            )
            .accessibilityIdentifier("privacy-archive-recovery-card")
        } else if model.archivedCopies.folders > 0 {
            archiveRecoveryCard(
                title: Text("Archived copies"),
                detail: Text(model.archivedCopies.bytes, format: .byteCount(style: .file)),
                action: deleteArchivedCopiesButton
            )
            .accessibilityIdentifier("privacy-archived-copies-card")
        }
    }

    private var deleteArchivedCopiesButton: some View {
        Button("Delete archived copies…") { confirmsArchivedCopiesDeletion = true }
            .disabled(model.archiveActionInFlight)
            .accessibilityIdentifier("privacy-delete-archived-copies")
    }

    /// The model refuses a second archive action while one runs.
    func runArchiveRestoreAction(_ action: @escaping () async -> Void) {
        Task { @MainActor in await action() }
    }

    private func archiveRecoveryCard(
        title: Text, detail: Text?, action: some View
    ) -> some View {
        HStack(spacing: GanchoTokens.Spacing.sm) {
            Image(systemName: "clock.arrow.circlepath")
                .foregroundStyle(GanchoTokens.Palette.ink2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                title
                    .font(.body.weight(.semibold))
                if let detail {
                    detail
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            action
        }
        .padding(GanchoTokens.Spacing.sm)
        .background(
            GanchoTokens.Palette.controlFill,
            in: RoundedRectangle(cornerRadius: GanchoTokens.Radius.md, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: GanchoTokens.Radius.md, style: .continuous)
                .strokeBorder(
                    GanchoTokens.Palette.hairline2, lineWidth: GanchoTokens.Stroke.hairline
                )
                .allowsHitTesting(false)
        )
        // The card's own id must not replace its buttons'.
        .accessibilityElement(children: .contain)
    }
}
