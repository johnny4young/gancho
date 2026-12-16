import AppKit
import Foundation
import GanchoAppCore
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
        /// `-ui-test-archive-restore scheduled|interrupted` pins the restore card;
        /// `copies` seeds one archived folder into the throwaway store, once.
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
            let folder = mcpConfigDirectory.appendingPathComponent(
                ".replaced-by-restore-ui-test", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? Data(count: 4096).write(to: folder.appendingPathComponent("gancho.sqlite"))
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

    /// Scans the store directory off the main actor for archived `.unreadable-*`
    /// generations that open with a currently reachable Keychain key.
    func refreshRecoverableArchives() async {
        let directory = mcpConfigDirectory
        #if DEBUG
            if let state = Self.uiTestArchiveRestoreState {
                pendingArchiveRestore = state == "scheduled"
                interruptedArchiveRestore = state == "interrupted"
                guard state == "copies" else { return }
                seedUITestArchivedCopy()
            }
        #endif
        // Refreshes overlap (launch, Privacy Center, after an action): only the
        // newest may publish, or a slow older scan brings back a deleted archive.
        archiveRefreshGeneration += 1
        let generation = archiveRefreshGeneration
        guard isProductionStoreLaunch else {
            let copies = await Task.detached(priority: .utility) {
                ArchivedStoreRecovery.archivedCopies(in: directory)
            }.value
            if generation == archiveRefreshGeneration { archivedCopies = copies }
            return
        }
        let (archives, copies) = await Task.detached(priority: .utility) {
            (
                ArchivedStoreRecovery.discover(in: directory),
                ArchivedStoreRecovery.deletableArchivedCopies(in: directory)
            )
        }.value
        guard generation == archiveRefreshGeneration else { return }
        let stillPending = ArchivedStoreRecovery.hasPendingRestore(in: directory)
        let interrupted = ArchivedStoreRecovery.hasInterruptedRestore(in: directory)
        let wasInterrupted = lastReportedInterruptedArchiveRestore
        let wasPending = lastReportedPendingArchiveRestore
        recoverableArchives = archives
        archivedCopies = copies
        pendingArchiveRestore = stillPending
        interruptedArchiveRestore = interrupted
        lastReportedInterruptedArchiveRestore = interrupted
        lastReportedPendingArchiveRestore = stillPending
        if interrupted, !wasInterrupted {
            diagnostics.record(
                String(localized: "Storage"),
                String(localized: "Couldn’t finish restoring archived history."))
        } else if stillPending, !interrupted, !wasPending {
            diagnostics.record(
                String(localized: "Storage"),
                String(
                    localized:
                        "Archived history restore is waiting for active CLI or MCP sessions to close before restarting."
                ))
        }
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
            String(localized: "Storage"),
            String(localized: "Couldn’t schedule the archived history restore."))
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
                String(localized: "Storage"),
                String(localized: "Couldn’t undo the archived history restore."))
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
                String(localized: "Storage"),
                String(localized: "Couldn’t cancel the archived history restore."))
            toasts.show(
                GanchoToast(
                    message: "Couldn’t cancel the archived history restore.", style: .warning))
        }
        await refreshRecoverableArchives()
        return cancelled
    }

    /// Permanently deletes the archived copies, then refreshes the card. Refused
    /// while a restore is scheduled or under way.
    func deleteArchivedCopies() async {
        guard !archiveActionInFlight else { return }
        archiveActionInFlight = true
        defer { archiveActionInFlight = false }
        let directory = mcpConfigDirectory
        let result = await Task.detached(priority: .userInitiated) {
            try? ArchivedStoreRecovery.deleteArchivedCopies(in: directory)
        }.value
        if result == nil {
            diagnostics.record(
                String(localized: "Storage"),
                String(localized: "Couldn’t delete the archived copies."))
        } else if let result, result.failedFolders > 0 {
            diagnostics.record(
                String(localized: "Storage"),
                String(localized: "Couldn’t delete some archived copies."))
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
