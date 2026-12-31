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
                if model.syncStatus == .paused(.iCloudDataDeleted) {
                    Button("Resume sync") { model.setSyncOptIn(.enabled) }
                        .accessibilityIdentifier("resume-sync")
                } else {
                    Button("Force sync") { model.forceSync() }
                        .accessibilityIdentifier("force-sync")
                }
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
                    "Gancho has no analytics. Optional iCloud sync uses your private iCloud account; verify the boundary with Little Snitch or any network monitor."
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

    /// The questions the archive cards ask. They hang on the window, since a card
    /// can go away while its question is open.
    func archiveQuestions(on content: some View) -> some View {
        swapQuestions(on: deletionQuestions(on: content))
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

    private func deletionQuestions(on content: some View) -> some View {
        content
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
    }

    private func swapQuestions(on content: some View) -> some View {
        content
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
                if let current = model.currentClipCountForPrivacy {
                    Text(
                        "This replaces your current \(current) clips with \(archive.clipCount) archived clips. Your current history will be kept for 30 days so you can undo this restore."
                    )
                } else {
                    Text(
                        "Your current history can’t be read. Gancho sets it aside and replaces it with \(archive.clipCount) archived clips."
                    )
                }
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
                if let current = model.currentClipCountForPrivacy {
                    Text(
                        "This restores your previous \(archive.clipCount) clips and sets aside your current \(current) clips as an archived history you can merge later."
                    )
                } else {
                    Text(
                        "Your current history can’t be read. Gancho sets it aside and restores your previous \(archive.clipCount) clips."
                    )
                }
            }
    }

    private var pendingArchiveMerge: Binding<BackupRestoreSession.Pending?> {
        Binding(
            get: { model.archiveMerge.pending },
            set: { if $0 == nil { model.archiveMerge.cancel() } })
    }

    /// One Form section per card, so several archives scroll with the rest.
    @ViewBuilder
    var archiveSections: some View {
        if model.interruptedArchiveRestore {
            archiveRecoveryCard(
                id: "privacy-archive-restore-interrupted",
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
        } else if model.pendingArchiveRestore {
            archiveRecoveryCard(
                id: "privacy-archive-restore-scheduled",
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
        } else {
            ForEach(model.recoverableArchives) { archive in
                archiveRecoveryCard(
                    id: "privacy-archive-recovery-card",
                    title: Text("Archived history found"),
                    detail: recoverableDetail(for: archive),
                    stackedActions: true,
                    action: HStack(spacing: GanchoTokens.Spacing.xs) {
                        Button("Delete…") { pendingArchiveDeletion = archive }
                            .disabled(model.archiveActionInFlight)
                            .accessibilityIdentifier("privacy-delete-archive-button")
                        Button("Replace history…") {
                            runArchiveRestoreAction {
                                await model.refreshCurrentClipCount()
                                pendingArchiveToRestore = archive
                            }
                        }
                        .disabled(model.archiveActionInFlight)
                        .accessibilityIdentifier("privacy-restore-archive-button")
                        if model.currentClipCountForPrivacy != nil {
                            Button("Merge clips") {
                                runArchiveRestoreAction {
                                    await model.mergeRecoverableArchive(archive)
                                }
                            }
                            .ganchoButtonStyle(.primary)
                            .disabled(model.archiveActionInFlight)
                            .accessibilityIdentifier("privacy-merge-archive-button")
                        }
                    }
                )
            }

            if let replaced = model.replacedArchives.first {
                archiveRecoveryCard(
                    id: "privacy-archive-undo-card",
                    title: Text("Undo last restore"),
                    detail: undoRestoreDetail(for: replaced),
                    action: Button("Undo last restore…") {
                        runArchiveRestoreAction {
                            await model.refreshCurrentClipCount()
                            pendingUndoRestore = replaced
                        }
                    }
                    .disabled(model.archiveActionInFlight)
                    .accessibilityIdentifier("privacy-undo-last-restore-button")
                )
            }

            if model.archivedCopies.folders > 0 {
                archiveRecoveryCard(
                    id: "privacy-archived-copies-card",
                    title: Text("Archived copies"),
                    detail: archivedCopiesDetail,
                    action: deleteArchivedCopiesButton
                )
            }
        }
    }

    private func recoverableDetail(for archive: RecoverableStoreArchive) -> Text {
        let dateText = archive.archivedAt.formatted(
            Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale))
        return Text("\(archive.clipCount) clips set aside on \(dateText).")
    }

    private func undoRestoreDetail(for archive: RecoverableStoreArchive) -> Text {
        guard let current = model.currentClipCountForPrivacy else {
            return Text("Restore \(archive.clipCount) replaced clips.")
        }
        if let expiresAt = archive.expiresAt {
            let dateText = expiresAt.formatted(
                Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale))
            return Text(
                "Restore \(archive.clipCount) replaced clips over your current \(current). Kept until \(dateText)."
            )
        }
        return Text(
            "Restore \(archive.clipCount) replaced clips over your current \(current)."
        )
    }

    private var archivedCopiesDetail: Text {
        let sizeText = model.archivedCopies.bytes.formatted(
            ByteCountFormatStyle(style: .file).locale(locale))
        if let expiry = model.archivedCopies.earliestExpiry {
            let dateText = expiry.formatted(
                Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale))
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
        id: String, title: Text, detail: Text?, stackedActions: Bool = false, action: some View
    ) -> some View {
        Section {
            Group {
                if stackedActions {
                    VStack(alignment: .leading, spacing: GanchoTokens.Spacing.sm) {
                        archiveCardHeader(title: title, detail: detail)
                        action
                            .fixedSize()
                            .frame(maxWidth: .infinity, alignment: .trailing)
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
            // The card's own id must not replace its buttons'.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(id)
        }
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
