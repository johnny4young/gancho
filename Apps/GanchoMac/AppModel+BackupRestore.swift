import Foundation
import GanchoAppCore
import GanchoDesign
import GanchoKit

/// Restoring runs on the model, not in Settings, so the question about older
/// clips still arrives after that window closes or shows another section.
extension AppModel {
    /// Runs a restore or an import under the policy it needs; a failure brings
    /// the previous history limit back.
    func withRestorePolicy<T>(
        keepingForever: Bool = false, _ work: (RetentionPolicy) async throws -> T
    ) async rethrows -> T {
        // A restored clip matching a hidden one would be deleted with it.
        await deletions.commitPending()
        return try await restoreQueue.run {
            try await RetentionPolicy.withRestorePolicy(
                in: defaults, keepingForever: keepingForever,
                syncIsOn: { syncOptIn.allowsSync },
                didChange: { retentionPolicy = $0 }, work)
        }
    }

    /// Checks a restore or an import against the policy it would run under, once
    /// no other one is holding a temporary policy.
    func planningRestore<T>(_ plan: (RetentionPolicy) async throws -> T) async rethrows -> T {
        await deletions.commitPending()
        return try await restoreQueue.run {
            try await plan(RetentionPolicy.effectivePolicyForRestore(in: defaults))
        }
    }

    func restoreBackup(from url: URL) {
        guard !backupRestore.isBusy else { return }
        let store = grdbForEngines
        Task {
            await backupRestore.begin(url, in: store) { store in
                try await self.planningRestore { policy in
                    try await GanchoArchive.inspectRestore(from: url, into: store, policy: policy)
                }
            } restore: { store in
                try await self.withRestorePolicy { policy in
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
        let protection: GanchoArchive.RestoreProtection =
            switch choice {
            case .restoredBoard: .putAtRiskInBoard(name: AppLanguage.localizedString("Restored"))
            case .pin: .pinAtRisk
            case .keepForever, .restoreAnyway: .none
            }
        // Only a restore that starts changes the history limit.
        return await session.confirm(in: grdbForEngines) { store in
            try await withRestorePolicy(keepingForever: choice == .keepForever) { policy in
                try await restore(store, protection, policy)
            }
        }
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
