import Foundation
import GanchoAppCore
import GanchoDesign
import GanchoKit

/// Restoring runs on the model, not in Settings, so the question about older
/// clips still arrives after that window closes or shows another section.
extension AppModel {
    /// Returns `retentionPolicy` with an untouched fresh-install 30-day default
    /// promoted in memory to 1 year, without mutating `defaults`.
    var effectiveRestoreRetentionPolicy: RetentionPolicy {
        var policy = retentionPolicy
        if RetentionPolicy.isAutoAssignedDefault(in: defaults),
            policy.global == RetentionPolicy.freshInstallGlobalWindow
        {
            policy.global = .year
        }
        return policy
    }

    /// Promotes an untouched fresh-install default for the duration of a
    /// restore that is starting now, restoring the marker if the restore fails.
    func withPromotedAutoAssignedRetention<T>(
        _ work: (RetentionPolicy) async throws -> T
    ) async rethrows -> T {
        let previousPolicy = retentionPolicy
        let promoted = RetentionPolicy.promoteAutoAssignedDefaultIfNeeded(in: defaults)
        if let promoted {
            retentionPolicy = promoted
        }
        do {
            return try await work(retentionPolicy)
        } catch {
            if let promoted, retentionPolicy == promoted {
                retentionPolicy = previousPolicy
                RetentionPolicy.restoreAutoAssignedDefault(previousPolicy, in: defaults)
            }
            throw error
        }
    }

    func restoreBackup(from url: URL) {
        guard !backupRestore.isBusy else { return }
        let store = grdbForEngines
        let inspectionPolicy = effectiveRestoreRetentionPolicy
        Task {
            await backupRestore.begin(url, in: store) { store in
                try await GanchoArchive.inspectRestore(
                    from: url, into: store, policy: inspectionPolicy)
            } restore: { store in
                try await self.withPromotedAutoAssignedRetention { policy in
                    try await GanchoArchive.restore(
                        from: url, into: store, protection: .none, policy: policy)
                }
            }
            if backupRestore.pending != nil {
                settingsWindow.showIfHidden(model: self)
            } else {
                await finishBackupRestore(from: url)
            }
        }
    }

    func confirmBackupRestore(from url: URL, choice: RestoreProtectionChoice) {
        Task {
            let ran = await confirmRestore(backupRestore, choice: choice) {
                store, protection, policy in
                try await GanchoArchive.restore(
                    from: url, into: store, protection: protection, policy: policy)
            }
            guard ran else { return }
            await finishBackupRestore(from: url)
        }
    }

    /// Runs what `session` was asking about with the chosen protection. A failure
    /// brings the previous history limit back.
    func confirmRestore(
        _ session: BackupRestoreSession, choice: RestoreProtectionChoice,
        restore: (GRDBClipboardStore, GanchoArchive.RestoreProtection, RetentionPolicy)
            async throws -> GanchoArchive.RestoreSummary
    ) async -> Bool {
        let previousPolicy = retentionPolicy
        let wasAutoAssigned =
            RetentionPolicy.isAutoAssignedDefault(in: defaults)
            && previousPolicy.global == RetentionPolicy.freshInstallGlobalWindow
        let basePolicy = effectiveRestoreRetentionPolicy
        let policy =
            choice == .keepForever ? basePolicy.keepingHistoryForever() : basePolicy
        let shouldUpdatePolicy = choice == .keepForever || wasAutoAssigned
        let protection: GanchoArchive.RestoreProtection =
            switch choice {
            case .restoredBoard: .putAtRiskInBoard(name: AppLanguage.localizedString("Restored"))
            case .pin: .pinAtRisk
            case .keepForever, .restoreAnyway: .none
            }
        let ran = await session.confirm(in: grdbForEngines) { store in
            // Only a restore that starts changes the history limit.
            if shouldUpdatePolicy { retentionPolicy = policy }
            return try await restore(store, protection, policy)
        }
        guard ran else { return false }
        // A limit chosen while the restore ran stays.
        if session.outcome == .failed, shouldUpdatePolicy, retentionPolicy == policy {
            retentionPolicy = previousPolicy
            if wasAutoAssigned {
                RetentionPolicy.restoreAutoAssignedDefault(previousPolicy, in: defaults)
            }
        }
        return true
    }

    func cancelBackupRestore(from url: URL) {
        backupRestore.cancel()
        #if DEBUG
            BackupRestoreUITestFixture.discard(url)
        #endif
    }

    private func finishBackupRestore(from url: URL) async {
        #if DEBUG
            BackupRestoreUITestFixture.discard(url)
        #endif
        guard case .restored = backupRestore.outcome else {
            // The path and decoder/storage details can contain private
            // filesystem metadata, so the entry stays content-free.
            diagnostics.record(
                AppLanguage.localizedString("Backup"),
                AppLanguage.localizedString("A backup couldn’t be restored."))
            return
        }
        await refreshAfterRestore()
    }

    func refreshAfterRestore() async {
        await refreshRecents()
        await refreshBoards()
        await savedFilters.load()
        await registerRecipeShortcuts()
        notifyStoreChanged(for: .clips)
        notifyStoreChanged(for: .boards)
        syncController.syncNow()
    }
}
