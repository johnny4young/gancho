import AppKit
import Foundation
import GanchoAppCore
import GanchoDesign
import GanchoKit

/// What the Settings › Privacy tiles say, read once per appearance. Counts,
/// sizes and flags only; never content.
struct PrivacyOverview: Equatable {
    var clips = 0
    var bytesOnDisk: Int64 = 0
    var protectedSkipsThisWeek = 0
    /// nil when there is no durable store to check.
    var encryption: StoreEncryptionReport?
}

extension AppModel {
    func privacyOverview(now: Date = .now) async -> PrivacyOverview {
        #if DEBUG
            // Snapshots pin the counts; a temporary store's size varies by run.
            if let fixed = Self.uiTestPrivacyOverview { return fixed }
        #endif
        var overview = PrivacyOverview()
        overview.clips = (try? await store.count()) ?? 0
        guard let fullStore else { return overview }
        overview.bytesOnDisk = await fullStore.diskUsage()
        overview.protectedSkipsThisWeek =
            (try? await fullStore.protectedSkips(lastDays: 7, now: now)) ?? 0
        overview.encryption = await fullStore.encryptionReport()
        return overview
    }

    #if DEBUG
        /// `-ui-test-privacy-overview <clips>:<bytes>:<skips>`, with a verified store.
        private static var uiTestPrivacyOverview: PrivacyOverview? {
            guard let index = CommandLine.arguments.firstIndex(of: "-ui-test-privacy-overview"),
                CommandLine.arguments.indices.contains(index + 1)
            else { return nil }
            let parts = CommandLine.arguments[index + 1].split(separator: ":").compactMap {
                Int64($0)
            }
            guard parts.count == 3 else { return nil }
            return PrivacyOverview(
                clips: Int(parts[0]), bytesOnDisk: parts[1], protectedSkipsThisWeek: Int(parts[2]),
                encryption: StoreEncryptionReport(
                    cipherVersion: "4.6.1", fileIsEncrypted: true, opensWithKey: true))
        }
    #endif

    #if DEBUG
        /// `-ui-test-archive-restore scheduled|interrupted|copies|recoverable|replaced|older|many|unopened`
        /// pins the Privacy Center archive cards on a throwaway store. The ones from
        /// `recoverable` on combine with commas; `older` and `many` add one and four
        /// archives to it, and `unopened` is a history that can't be read. `nothing`,
        /// `updated` or `added` fixes what a merge did, and `partial` that it left
        /// something out.
        private static var uiTestArchiveRestoreState: String? {
            guard let index = CommandLine.arguments.firstIndex(of: "-ui-test-archive-restore"),
                CommandLine.arguments.indices.contains(index + 1)
            else { return nil }
            return CommandLine.arguments[index + 1]
        }

        private static var seededUITestArchivedCopy = false

        private func seedUITestArchivedCopy() {
            guard !isProductionStoreLaunch, !Self.seededUITestArchivedCopy else { return }
            Self.seededUITestArchivedCopy = true
            let epoch = Int(Date().timeIntervalSince1970)
            let folder = mcpConfigDirectory.appendingPathComponent(
                ".replaced-by-restore-\(epoch)-uitest", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? Data(count: 4096).write(to: folder.appendingPathComponent("gancho.sqlite"))
        }

        private static let uiTestArchiveDate = Date()
        private static var seededUITestArchives = false

        /// Archives whose folders exist, so deleting one takes its card away.
        private func uiTestRecoverableArchives(
            olderCount: Int, in directory: URL
        ) -> [RecoverableStoreArchive] {
            guard !isProductionStoreLaunch else { return [] }
            let manager = FileManager.default
            let pinned = (0...olderCount).map { index in
                (
                    Self.uiTestArchiveDate.addingTimeInterval(Double(index) * -40 * 86_400),
                    index == 0 ? 18 : 8 - index
                )
            }
            let archives = pinned.map { date, clipCount in
                let name = ".unreadable-\(Int(date.timeIntervalSince1970))-uitest"
                return RecoverableStoreArchive(
                    id: name, url: directory.appendingPathComponent(name, isDirectory: true),
                    archivedAt: date, clipCount: clipCount,
                    keySource: .synchronizable, kind: .unreadable, expiresAt: nil)
            }
            if !Self.seededUITestArchives {
                Self.seededUITestArchives = true
                for archive in archives {
                    try? manager.createDirectory(
                        at: archive.url, withIntermediateDirectories: true)
                }
            }
            return archives.filter { manager.fileExists(atPath: $0.url.path) }
        }

        /// Returns `true` when the launch flag pins the archive cards completely.
        private func applyUITestArchiveRestoreStateIfRequested(in directory: URL) -> Bool {
            guard let state = Self.uiTestArchiveRestoreState else { return false }
            if state == "scheduled" || state == "interrupted" {
                pendingArchiveRestore = state == "scheduled"
                interruptedArchiveRestore = state == "interrupted"
                recoverableArchives = []
                replacedArchives = []
                return true
            }
            if state == "copies" {
                pendingArchiveRestore = false
                interruptedArchiveRestore = false
                seedUITestArchivedCopy()
                return false
            }
            let tokens = Set(state.split(separator: ",").map(String.init))
            guard tokens.contains("recoverable") || tokens.contains("replaced") else {
                return false
            }
            pendingArchiveRestore = false
            interruptedArchiveRestore = false
            currentClipCountForPrivacy = tokens.contains("unopened") ? nil : 42
            let now = Date()
            let expiry = now.addingTimeInterval(
                ArchivedStoreRecovery.archivedCopyRetentionInterval)
            recoverableArchives =
                tokens.contains("recoverable")
                ? uiTestRecoverableArchives(
                    olderCount: tokens.contains("many") ? 4 : tokens.contains("older") ? 1 : 0,
                    in: directory) : []
            replacedArchives =
                tokens.contains("replaced")
                ? [
                    RecoverableStoreArchive(
                        id: ".replaced-by-restore-\(Int(now.timeIntervalSince1970))-uitest",
                        url: directory.appendingPathComponent(
                            ".replaced-by-restore-uitest", isDirectory: true),
                        archivedAt: now, clipCount: 25,
                        keySource: .local, kind: .replacedByRestore, expiresAt: expiry)
                ] : []
            let folderCount = recoverableArchives.count + replacedArchives.count
            archivedCopies = ArchivedCopies(
                folders: folderCount,
                bytes: Int64(folderCount * 4096),
                earliestExpiry: replacedArchives.first?.expiresAt)
            return true
        }
    #endif

    /// The Privacy Center's Verify: re-reads the store on this Mac, no network.
    func verifyEncryption() async -> StoreEncryptionReport? {
        await fullStore?.encryptionReport()
    }

    /// The clips "Forget recent clips" would remove right now.
    func forgettableClips(_ window: ForgetRecentWindow) async -> [ClipItem] {
        guard let fullStore else { return [] }
        let clips = (try? await fullStore.forgettableClips(since: window.cutoff())) ?? []
        // A delete awaiting Undo is already gone from every list.
        return clips.filter { !pendingDeletionIDs.contains($0.id) }
    }

    /// Removes exactly the clips the user was shown, through the panel's
    /// undoable delete; a copy that landed after the count stays.
    func forget(_ clips: [ClipItem]) {
        delete(clips.filter { !pendingDeletionIDs.contains($0.id) })
    }

    /// Starts the local verified key broker for production launches so bundled
    /// CLI and MCP processes can reach the store key while Gancho is running.
    func startStoreKeyBrokerIfNeeded() {
        guard isProductionStoreLaunch, fullStore != nil, storeKeyBroker == nil else { return }
        let directory = mcpConfigDirectory
        guard
            let broker = try? StoreKeyBrokerServer(
                directory: directory,
                keyProvider: {
                    KeychainPassphraseStore().loadReachableKeyForBroker(matching: directory)
                })
        else { return }
        if (try? broker.start()) != nil {
            storeKeyBroker = broker
        }
    }

    func stopStoreKeyBroker() {
        storeKeyBroker?.stop()
        storeKeyBroker = nil
    }

    /// Persisted first-run activation floor for 30-day superseded copy auto-expiry.
    func archivedCopyExpiryFloor(now: Date = .now) -> Date {
        ArchivedStoreRecovery.expiryActivationDate(in: defaults, now: now)
    }

    /// Prunes expired superseded archived copies off the main actor during launch
    /// and retention ticks. Never touches `.unreadable-*` archives.
    func pruneExpiredArchivedCopiesIfNeeded(now: Date = .now) async {
        // Without an open store, a copy may be the only history left.
        guard isProductionStoreLaunch, !archiveActionInFlight, let store = grdbForEngines
        else { return }
        let directory = mcpConfigDirectory
        let floor = archivedCopyExpiryFloor(now: now)
        let deleted = await Task.detached(priority: .utility) {
            let result = try? await ArchivedStoreRecovery.pruneExpiredArchivedCopies(
                in: directory, beside: store, expiryFloor: floor, now: now)
            return result?.deleted.folders ?? 0
        }.value
        if deleted > 0 {
            await refreshRecoverableArchives()
        }
    }

    /// Scans the store directory off the main actor for archived `.unreadable-*`
    /// and `.replaced-by-restore-*` generations that open with a reachable Keychain key.
    func refreshRecoverableArchives() async {
        let directory = mcpConfigDirectory
        let expiryFloor = archivedCopyExpiryFloor()
        #if DEBUG
            if applyUITestArchiveRestoreStateIfRequested(in: directory) {
                return
            }
        #endif
        // Refreshes overlap (launch, Privacy Center, after an action): only the
        // newest may publish, or a slow older scan brings back a deleted archive.
        archiveRefreshGeneration += 1
        let generation = archiveRefreshGeneration
        let totalCount = try? await grdbForEngines?.totalRowCount()
        guard isProductionStoreLaunch else {
            let copies = await Task.detached(priority: .utility) {
                ArchivedStoreRecovery.archivedCopies(in: directory, expiryFloor: expiryFloor)
            }.value
            if generation == archiveRefreshGeneration {
                archivedCopies = copies
                currentClipCountForPrivacy = totalCount
            }
            return
        }
        let (archives, copies) = await Task.detached(priority: .utility) {
            (
                ArchivedStoreRecovery.discover(in: directory, expiryFloor: expiryFloor),
                ArchivedStoreRecovery.deletableArchivedCopies(
                    in: directory, expiryFloor: expiryFloor)
            )
        }.value
        guard generation == archiveRefreshGeneration else { return }
        let stillPending = ArchivedStoreRecovery.hasPendingRestore(in: directory)
        let interrupted = ArchivedStoreRecovery.hasInterruptedRestore(in: directory)
        let wasInterrupted = lastReportedInterruptedArchiveRestore
        let wasPending = lastReportedPendingArchiveRestore
        recoverableArchives = archives.filter { $0.kind == .unreadable }
        replacedArchives = archives.filter { $0.kind == .replacedByRestore }
        archivedCopies = copies
        currentClipCountForPrivacy = totalCount
        pendingArchiveRestore = stillPending
        interruptedArchiveRestore = interrupted
        lastReportedInterruptedArchiveRestore = interrupted
        lastReportedPendingArchiveRestore = stillPending
        if interrupted, !wasInterrupted {
            diagnostics.record(
                AppLanguage.localizedString("Storage"),
                AppLanguage.localizedString("Couldn’t finish restoring archived history."))
        } else if stillPending, !interrupted, !wasPending {
            diagnostics.record(
                AppLanguage.localizedString("Storage"),
                AppLanguage.localizedString(
                    "Archived history restore is waiting for active CLI or MCP sessions to close before restarting."
                ))
        }
    }

    /// Reads the count again, for a question about to show it.
    func refreshCurrentClipCount() async {
        #if DEBUG
            if Self.uiTestArchiveRestoreState != nil {
                currentClipCountForPrivacy = currentClipCountForPrivacy.map { $0 + 1 }
                return
            }
        #endif
        currentClipCountForPrivacy = try? await grdbForEngines?.totalRowCount()
    }

    /// Merges the archive, or leaves the question about its expiring clips in
    /// `archiveMerge.pending`. The model owns that question, so it still arrives
    /// after the Privacy Center closes.
    func mergeRecoverableArchive(_ archive: RecoverableStoreArchive) async {
        #if DEBUG
            let state = Self.uiTestArchiveRestoreState?.split(separator: ",") ?? []
            let outcomes: [Substring: ArchivedStoreRecovery.MergeOutcome] = [
                "nothing": .nothingNew, "updated": .updatedHistory, "added": .addedClips(3)
            ]
            if let outcome = state.compactMap({ outcomes[$0] }).first {
                announceArchiveMerge(outcome, isComplete: !state.contains("partial"))
                return
            }
        #endif
        guard !archiveActionInFlight, !archiveMerge.isBusy else { return }
        archiveActionInFlight = true
        defer { archiveActionInFlight = false }
        let directory = mcpConfigDirectory
        let inspectionPolicy = RetentionPolicy.effectivePolicyForRestore(in: defaults)
        await archiveMerge.begin(archive.url, in: grdbForEngines) { store in
            try await ArchivedStoreRecovery.inspectMerge(
                archive: archive, in: directory, into: store, policy: inspectionPolicy)
        } restore: { store in
            try await self.withRestorePolicy { policy in
                try await self.mergeArchive(archive, into: store, protection: .none, policy: policy)
            }
        }
        if archiveMerge.pending != nil {
            privacyCenterWindow.showIfHidden(model: self)
        } else {
            await finishArchiveMerge()
        }
    }

    func confirmArchiveMerge(
        _ pending: BackupRestoreSession.Pending, choice: RestoreProtectionChoice
    ) async {
        guard !archiveActionInFlight else { return }
        guard let archive = recoverableArchives.first(where: { $0.url == pending.url }) else {
            archiveMerge.cancel()
            reportArchiveMergeFailure()
            return
        }
        archiveActionInFlight = true
        defer { archiveActionInFlight = false }
        let ran = await confirmRestore(archiveMerge, choice: choice) { store, protection, policy in
            try await mergeArchive(archive, into: store, protection: protection, policy: policy)
        }
        guard ran else { return }
        await finishArchiveMerge()
    }

    private func mergeArchive(
        _ archive: RecoverableStoreArchive, into store: GRDBClipboardStore,
        protection: GanchoArchive.RestoreProtection, policy: RetentionPolicy
    ) async throws -> GanchoArchive.RestoreSummary {
        let summary = try await ArchivedStoreRecovery.merge(
            archive: archive, in: mcpConfigDirectory, into: store,
            protection: protection, policy: policy)
        announceArchiveMergeSummary(summary)
        return GanchoArchive.RestoreSummary(
            inserted: summary.insertedClips, skippedDuplicates: summary.skippedDuplicates,
            boardsCreated: summary.boardsCreated)
    }

    private func finishArchiveMerge() async {
        if case .restored = archiveMerge.outcome {
            await refreshAfterRestore()
        } else {
            reportArchiveMergeFailure()
        }
        await refreshRecoverableArchives()
    }

    private func reportArchiveMergeFailure() {
        diagnostics.record(
            AppLanguage.localizedString("Storage"),
            AppLanguage.localizedString("Couldn’t merge archived history."))
        toasts.show(GanchoToast(message: "Couldn’t merge archived history.", style: .warning))
    }

    private func announceArchiveMergeSummary(_ summary: ArchivedStoreRecovery.MergeSummary) {
        let skippedBlobs = summary.missingBlobs + summary.damagedBlobs
        if skippedBlobs > 0 {
            let message = LocalizedStringResource(
                "Merged archived history with \(skippedBlobs) unreadable media items skipped."
            ).string(in: AppLanguage.current.resolvedLocale)
            diagnostics.record(AppLanguage.localizedString("Storage"), message)
        }
        announceArchiveMerge(summary.outcome, isComplete: summary.isComplete)
    }

    private func announceArchiveMerge(
        _ outcome: ArchivedStoreRecovery.MergeOutcome, isComplete: Bool
    ) {
        let message: LocalizedStringResource =
            switch outcome {
            case .nothingNew: "Nothing new to merge."
            case .updatedHistory: "Updated your current history."
            case .addedClips(let clips): "Merged \(clips) clips."
            case .addedClipsAndBoards(let clips, let boards):
                "Merged \(clips) clips and \(boards) boards."
            }
        toasts.show(
            GanchoToast(
                message: message,
                detail: isComplete ? nil : "Some archived content wasn’t added.",
                style: isComplete ? .success : .warning))
    }

    /// Schedules an archived history restore off the main actor for the next
    /// launch before any database pool acquires a generation lease.
    @discardableResult
    func scheduleArchiveRestore(_ archive: RecoverableStoreArchive) async -> Bool {
        guard !archiveActionInFlight else { return false }
        archiveActionInFlight = true
        defer { archiveActionInFlight = false }
        let directory = mcpConfigDirectory
        let scheduled = await Task.detached(priority: .userInitiated) {
            do {
                try ArchivedStoreRecovery.scheduleRestore(archive, in: directory)
                return true
            } catch {
                return false
            }
        }.value
        if scheduled {
            pendingArchiveRestore = true
            return true
        }
        diagnostics.record(
            AppLanguage.localizedString("Storage"),
            AppLanguage.localizedString("Couldn’t schedule the archived history restore."))
        await refreshRecoverableArchives()
        toasts.show(
            GanchoToast(
                message: "Couldn’t schedule the archived history restore.", style: .warning))
        return false
    }

    /// Rolls back a restore that could not finish; the caller relaunches so
    /// the previous history opens.
    func undoInterruptedArchiveRestore() async -> Bool {
        guard !archiveActionInFlight else { return false }
        archiveActionInFlight = true
        defer { archiveActionInFlight = false }
        let directory = mcpConfigDirectory
        let undone = await Task.detached(priority: .userInitiated) {
            (try? ArchivedStoreRecovery.undoInterruptedRestore(in: directory)) != nil
        }.value
        if !undone {
            diagnostics.record(
                AppLanguage.localizedString("Storage"),
                AppLanguage.localizedString("Couldn’t undo the archived history restore."))
            await refreshRecoverableArchives()
            toasts.show(
                GanchoToast(
                    message: "Couldn’t undo the archived history restore.", style: .warning))
        }
        return undone
    }

    /// Drops a scheduled restore that has not started; CLI and MCP sessions
    /// holding the store keep running.
    @discardableResult
    func cancelScheduledArchiveRestore() async -> Bool {
        guard !archiveActionInFlight else { return false }
        archiveActionInFlight = true
        defer { archiveActionInFlight = false }
        let directory = mcpConfigDirectory
        let cancelled = await Task.detached(priority: .userInitiated) {
            (try? ArchivedStoreRecovery.cancelPendingRestore(in: directory)) != nil
        }.value
        if !cancelled {
            diagnostics.record(
                AppLanguage.localizedString("Storage"),
                AppLanguage.localizedString("Couldn’t cancel the archived history restore."))
            toasts.show(
                GanchoToast(
                    message: "Couldn’t cancel the archived history restore.", style: .warning))
        }
        await refreshRecoverableArchives()
        return cancelled
    }

    /// Permanently deletes one archived copy, or all of them, then refreshes the
    /// cards. Refused while a restore is scheduled or under way.
    func deleteArchivedCopies(only archive: RecoverableStoreArchive? = nil) async {
        guard !archiveActionInFlight else { return }
        archiveActionInFlight = true
        defer { archiveActionInFlight = false }
        let directory = mcpConfigDirectory
        let result = await Task.detached(priority: .userInitiated) {
            if let archive {
                return try? ArchivedStoreRecovery.deleteArchivedCopy(
                    named: archive.id, in: directory)
            }
            return try? ArchivedStoreRecovery.deleteArchivedCopies(in: directory)
        }.value
        if result == nil {
            diagnostics.record(
                AppLanguage.localizedString("Storage"),
                AppLanguage.localizedString("Couldn’t delete the archived copies."))
            toasts.show(
                GanchoToast(message: "Couldn’t delete the archived copies.", style: .warning))
        } else if let result, result.failedFolders > 0 {
            diagnostics.record(
                AppLanguage.localizedString("Storage"),
                AppLanguage.localizedString("Couldn’t delete some archived copies."))
            toasts.show(
                GanchoToast(message: "Couldn’t delete some archived copies.", style: .warning))
        }
        await refreshRecoverableArchives()
    }

    /// Relaunches Gancho only after this process has exited and released its
    /// single-instance responder and store generation lease.
    func relaunchAfterArchiveRestore() {
        stopStoreKeyBroker()
        let pid = String(ProcessInfo.processInfo.processIdentifier)
        let bundlePath = Bundle.main.bundleURL.path
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = [
            "-c",
            "while kill -0 \"$1\" 2>/dev/null; do sleep 0.05; done; exec /usr/bin/open \"$2\"",
            "gancho-relaunch",
            pid,
            bundlePath
        ]
        try? helper.run()
        NSApp.terminate(nil)
    }
}

extension AppModel {
    /// A secret can be revealed only while previews show and no screen is
    /// shared, even after "Show anyway".
    var secretRevealAllowed: Bool {
        !previewsHidden && sharingAppName == nil
    }

    /// The peek's timed reveal reads one secret's text on demand.
    func revealedSecretText(_ item: ClipItem) async -> String? {
        guard let fullStore else { return nil }
        return await SecretReveal.text(for: item, allowed: secretRevealAllowed) { id in
            try await fullStore.content(for: id)
        }
    }
}
