import Foundation
import GanchoAppCore
import GanchoDesign
import GanchoKit

/// Restoring runs on the model, not in Settings, so the question about older
/// clips still arrives after that window closes or shows another section.
extension AppModel {
    func restoreBackup(from url: URL) {
        guard !backupRestore.isBusy else { return }
        let store = grdbForEngines
        let policy = retentionPolicy
        Task {
            await backupRestore.begin(url, in: store) { store in
                try await GanchoArchive.inspectRestore(from: url, into: store, policy: policy)
            } restore: { store in
                try await GanchoArchive.restore(from: url, into: store)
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
    @discardableResult
    func confirmRestore(
        _ session: BackupRestoreSession, choice: RestoreProtectionChoice,
        restore: (GRDBClipboardStore, GanchoArchive.RestoreProtection, RetentionPolicy)
            async throws -> GanchoArchive.RestoreSummary
    ) async -> Bool {
        let previousPolicy = retentionPolicy
        if choice == .keepForever {
            retentionPolicy = previousPolicy.keepingHistoryForever()
        }
        let policy = retentionPolicy
        let protection: GanchoArchive.RestoreProtection =
            switch choice {
            case .restoredBoard: .putAtRiskInBoard(name: AppLanguage.localizedString("Restored"))
            case .pin: .pinAtRisk
            case .keepForever, .restoreAnyway: .none
            }
        let ran = await session.confirm(in: grdbForEngines) { store in
            try await restore(store, protection, policy)
        }
        guard ran else {
            if choice == .keepForever, retentionPolicy == policy {
                retentionPolicy = previousPolicy
            }
            return false
        }
        // A limit chosen while the restore ran stays.
        if session.outcome == .failed, choice == .keepForever, retentionPolicy == policy {
            retentionPolicy = previousPolicy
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
