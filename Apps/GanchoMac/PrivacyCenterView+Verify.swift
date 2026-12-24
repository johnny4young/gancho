import GanchoAppCore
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
            .alert(
                "Replace current history?",
                isPresented: Binding(
                    get: { pendingArchiveToRestore != nil },
                    set: { if !$0 { pendingArchiveToRestore = nil } }),
                presenting: pendingArchiveToRestore
            ) { archive in
                Button("Replace and Relaunch", role: .destructive) {
                    pendingArchiveToRestore = nil
                    // Refused, without a relaunch, while another archive action runs.
                    runArchiveRestoreAction {
                        if await model.scheduleArchiveRestore(archive) {
                            model.relaunchAfterArchiveRestore()
                        }
                    }
                }
                Button("Cancel", role: .cancel) { pendingArchiveToRestore = nil }
            } message: { archive in
                Text(
                    "This replaces your current \(model.currentClipCountForPrivacy) clips with \(archive.clipCount) archived clips. Your current history will be kept for 30 days so you can undo this restore."
                )
            }
            .alert(
                "Delete archived history?",
                isPresented: Binding(
                    get: { pendingArchiveDeletion != nil },
                    set: { if !$0 { pendingArchiveDeletion = nil } }),
                presenting: pendingArchiveDeletion
            ) { archive in
                Button("Delete", role: .destructive) {
                    pendingArchiveDeletion = nil
                    runArchiveRestoreAction { await model.deleteArchivedCopies(only: archive) }
                }
                Button("Cancel", role: .cancel) { pendingArchiveDeletion = nil }
            } message: { archive in
                Text(
                    "Its \(archive.clipCount) clips are permanently deleted from this Mac. Your current history stays."
                )
            }
            .alert(
                "Undo last restore?",
                isPresented: Binding(
                    get: { pendingUndoRestore != nil },
                    set: { if !$0 { pendingUndoRestore = nil } }),
                presenting: pendingUndoRestore
            ) { archive in
                Button("Undo and Relaunch") {
                    pendingUndoRestore = nil
                    runArchiveRestoreAction {
                        if await model.scheduleArchiveRestore(archive) {
                            model.relaunchAfterArchiveRestore()
                        }
                    }
                }
                Button("Cancel", role: .cancel) { pendingUndoRestore = nil }
            } message: { archive in
                Text(
                    "This restores your previous \(archive.clipCount) clips and sets aside your current \(model.currentClipCountForPrivacy) clips as an archived history you can merge later."
                )
            }
            .sheet(item: pendingArchiveMerge) { pending in
                BackupRestoreProtectionSheet(
                    inspection: pending.inspection,
                    onConfirm: { choice in
                        runArchiveRestoreAction {
                            await model.confirmArchiveMerge(pending, choice: choice)
                        }
                    },
                    onCancel: { model.archiveMerge.cancel() })
            }
    }

    private var pendingArchiveMerge: Binding<BackupRestoreSession.Pending?> {
        Binding(
            get: { model.archiveMerge.pending },
            set: { if $0 == nil { model.archiveMerge.cancel() } })
    }

    @ViewBuilder
    private var archiveCardContent: some View {
        if model.interruptedArchiveRestore {
            archiveRecoveryCard(
                title: Text("Couldn’t finish restoring"),
                detail: nil,
                stackedActions: true,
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
                stackedActions: true,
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
        } else {
            VStack(spacing: GanchoTokens.Spacing.sm) {
                ForEach(model.recoverableArchives) { archive in
                    archiveRecoveryCard(
                        title: Text("Archived history found"),
                        detail: Text(
                            "\(archive.clipCount) clips set aside on \(archive.archivedAt.formatted(date: .abbreviated, time: .omitted)) can be merged into your history."
                        ),
                        stackedActions: true,
                        action: HStack(spacing: GanchoTokens.Spacing.xs) {
                            Button("Delete…") { pendingArchiveDeletion = archive }
                                .disabled(model.archiveActionInFlight)
                                .accessibilityIdentifier("privacy-delete-archive-button")
                            Button("Replace history…") { pendingArchiveToRestore = archive }
                                .disabled(model.archiveActionInFlight)
                                .accessibilityIdentifier("privacy-restore-archive-button")
                            Button("Merge clips") {
                                runArchiveRestoreAction {
                                    await model.mergeRecoverableArchive(archive)
                                }
                            }
                            .ganchoButtonStyle(.primary)
                            .disabled(model.archiveActionInFlight)
                            .accessibilityIdentifier("privacy-merge-archive-button")
                        }
                    )
                    .accessibilityIdentifier("privacy-archive-recovery-card")
                }

                if let replaced = model.replacedArchives.first {
                    archiveRecoveryCard(
                        title: Text("Undo last restore"),
                        detail: undoRestoreDetail(for: replaced),
                        action: Button("Undo last restore…") { pendingUndoRestore = replaced }
                            .disabled(model.archiveActionInFlight)
                            .accessibilityIdentifier("privacy-undo-last-restore-button")
                    )
                    .accessibilityIdentifier("privacy-archive-undo-card")
                }

                if model.archivedCopies.folders > 0 {
                    archiveRecoveryCard(
                        title: Text("Archived copies"),
                        detail: archivedCopiesDetail,
                        action: deleteArchivedCopiesButton
                    )
                    .accessibilityIdentifier("privacy-archived-copies-card")
                }
            }
        }
    }

    private func undoRestoreDetail(for archive: RecoverableStoreArchive) -> Text {
        if let expiresAt = archive.expiresAt {
            let dateText = expiresAt.formatted(date: .abbreviated, time: .omitted)
            return Text(
                "Restore \(archive.clipCount) replaced clips over your current \(model.currentClipCountForPrivacy). Kept until \(dateText)."
            )
        }
        return Text(
            "Restore \(archive.clipCount) replaced clips over your current \(model.currentClipCountForPrivacy)."
        )
    }

    private var archivedCopiesDetail: Text {
        let sizeText = model.archivedCopies.bytes.formatted(.byteCount(style: .file))
        if let expiry = model.archivedCopies.earliestExpiry {
            let dateText = expiry.formatted(date: .abbreviated, time: .omitted)
            return Text("\(sizeText) · Next automatic removal on \(dateText)")
        }
        return Text(verbatim: sizeText)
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
        title: Text, detail: Text?, stackedActions: Bool = false, action: some View
    ) -> some View {
        Group {
            if stackedActions {
                VStack(alignment: .leading, spacing: GanchoTokens.Spacing.sm) {
                    archiveCardHeader(title: title, detail: detail)
                    HStack(spacing: GanchoTokens.Spacing.xs) {
                        Spacer(minLength: 0)
                        action
                            .fixedSize()
                    }
                }
            } else {
                HStack(spacing: GanchoTokens.Spacing.sm) {
                    archiveCardHeader(title: title, detail: detail)
                    Spacer(minLength: 0)
                    action
                        .fixedSize()
                }
            }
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

    private func archiveCardHeader(title: Text, detail: Text?) -> some View {
        HStack(alignment: .top, spacing: GanchoTokens.Spacing.sm) {
            Image(systemName: "clock.arrow.circlepath")
                .foregroundStyle(GanchoTokens.Palette.ink2)
                .padding(.top, 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                title
                    .font(.body.weight(.semibold))
                if let detail {
                    detail
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
